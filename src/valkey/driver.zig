//! The loop's side of the Valkey pool (roadmap core 14).
//!
//! Job:
//!   Drive the pool's command connections (pool.zig) over the I/O boundary: connect each
//!   slot to Valkey's address, log in with HELLO 3 and AUTH, send each command and read its
//!   one reply, each under the pool's deadline, and connect a closed slot again once its
//!   retry time has come. Commands wait in a bounded line for a logged-in connection; one
//!   that finds none free within `Settings.wait_ns` ends with `error.ConnectionUnavailable`,
//!   so nothing waits unbounded while Valkey is down or restarting.
//!
//! Generic over the I/O type (`comptime IO: type`), so the simulator drives this code and
//! the server the real ring. The driver owns no poll: the loop polls the I/O type and hands
//! each completion whose id `owns` to `onCompletion`, then calls `tick` once a tick.
//! Operation ids are a serial above 16 bits that hold `id_index_first` plus the slot, an
//! index no connection table reaches, so the loop tells them apart from its own.
//!
//! Each logged-in connection keeps a receive in flight, so Valkey closing it while it idles
//! (a restart, a crash) is seen at once and the slot connects again, instead of the next
//! command finding it dead. A slot has at most that receive and one connect or send in
//! flight, plus one cancel while it drains. A slot whose deadline passes, or whose
//! connection fails, with operations in flight is dropped (a cancel once its drops run out)
//! and its entry released once they are back, so no completion outlives its connection.
//! Bytes nothing asked for (after a whole reply, or while idle) break the protocol: the
//! connection is closed.
//!
//! Stopping: `stop` ends every command still waiting for a connection, closes every slot
//! (a command on one ends with `error.ConnectionLost`) and connects none again; `finished`
//! says when every operation is back, every entry released and every result taken.
//!
//! Inputs:
//!   Settings at startup; commands with the caller's tags; completions; the monotonic time.
//!
//! Outputs:
//!   Each command ends exactly once, taken from `nextDone` in the order they ended: the
//!   command's result (commands.zig), or why it got none. Strings in a result are slices of
//!   the connection's reply buffer: they stay valid until the next `tick`, since the driver
//!   reads nothing more into that buffer until the result is taken and a tick has passed.
//!
//! A receive names at most what the I/O types take at once (`http_request_size_max`); a
//! longer reply is read a chunk at a time, as for any short read.
//!
//! Limits (src/constants.zig):
//!   valkey_connections_max, valkey_message_size_max, valkey_commands_max,
//!   valkey_connection_wait_ns, valkey_reply_values_max, and the pool's timeouts.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const connections = @import("../live/connections.zig");
const resp3 = @import("resp3.zig");
const commands = @import("commands.zig");
const pool_type = @import("pool.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;

pub const slots_max: u32 = pool_type.slots_max;
pub const commands_max: u32 = constants.valkey_commands_max;
const message_size = constants.valkey_message_size_max;
/// The most one receive may name: what the I/O types take (`io.real`).
const receive_chunk_max: u32 = constants.http_request_size_max;
const values_max = constants.valkey_reply_values_max;

/// The index an operation id carries for slot 0; slot n carries this plus n.
pub const id_index_first: u32 = 0xff00;
const index_mask: io.OperationId = std.math.maxInt(u16);
const serial_max: u64 = std.math.maxInt(u48);

comptime {
    // No table entry's index, nor the server's accept index (the largest u16), is a slot's.
    assert(constants.connection_table_size_max <= id_index_first);
    assert(id_index_first + slots_max < std.math.maxInt(u16));
    assert(commands_max > 0 and slots_max > 0);
    // A whole command fits one send the I/O types take; a reply may need several receives.
    assert(message_size <= constants.http_response_size_max);
    assert(receive_chunk_max < message_size);
}

pub const Settings = struct {
    address: io.Address,
    username: []const u8,
    password: []const u8,
    /// Command connections, 1 to `slots_max`.
    size: u32 = slots_max,
    timeouts: pool_type.Timeouts = .{},
    wait_ns: u64 = constants.valkey_connection_wait_ns,
};

/// Why a command got no result. `ConnectionUnavailable`: no logged-in connection came free
/// within the wait. `TimedOut`: its reply didn't come within the command timeout; the
/// connection was closed. `ConnectionLost`: the connection failed, closed or broke the
/// protocol while the command was on it. `PushLengthShort`: as in commands.zig. The
/// encoder's errors: the command broke its rules, and was never sent.
pub const CommandError = error{
    ConnectionUnavailable,
    TimedOut,
    ConnectionLost,
    PushLengthShort,
} || commands.EncodeError;

pub const SubmitError = error{QueueFull};

pub const PasswordError = error{
    /// Shorter than `valkey_password_size_min`, which deploy/valkey/start.sh refuses too.
    PasswordTooShort,
    /// Longer than `valkey_password_size_max`.
    PasswordTooLong,
    /// Holds a byte other than a letter or a digit, as deploy/valkey/start.sh requires.
    PasswordInvalid,
};

/// Checks a password read at startup against the rules Valkey's start script applies, so a
/// password Valkey would never have been started with is refused by name at once instead
/// of failing every login.
pub fn checkPassword(password: []const u8) PasswordError!void {
    if (password.len < constants.valkey_password_size_min) return error.PasswordTooShort;
    if (password.len > constants.valkey_password_size_max) return error.PasswordTooLong;
    for (password) |byte| if (!std.ascii.isAlphanumeric(byte)) return error.PasswordInvalid;
    // HELLO's encoder refuses an empty credential; this one is never empty.
    assert(password.len > 0);
    assert(constants.valkey_password_size_min > 0);
}

test "driver: checkPassword takes letters and digits within the length limits only" {
    const shortest: [constants.valkey_password_size_min]u8 = @splat('a');
    const longest: [constants.valkey_password_size_max]u8 = @splat('Z');
    try checkPassword(&shortest);
    try checkPassword(&longest);
    try checkPassword("0123456789abcdefghijklmnopqrstuvwxyzABCDEF");
    try std.testing.expectError(error.PasswordTooShort, checkPassword(shortest[1..]));
    try std.testing.expectError(error.PasswordTooShort, checkPassword(""));
    const too_long: [constants.valkey_password_size_max + 1]u8 = @splat('a');
    try std.testing.expectError(error.PasswordTooLong, checkPassword(&too_long));
    var bad = shortest;
    for ([_]u8{ ' ', '-', '\n', 0, 0xff }) |byte| {
        bad[7] = byte;
        try std.testing.expectError(error.PasswordInvalid, checkPassword(&bad));
    }
}

pub const Done = struct {
    tag: u64,
    result: CommandError!commands.Result,
};

pub const Phase = enum(u8) {
    /// No socket: connects again once the pool's retry time has come.
    closed,
    connecting,
    /// HELLO being sent and its reply read.
    login,
    /// Logged in, no command on it; a receive waits on it unless a result holds its buffer.
    ready,
    /// A command being sent and its reply read.
    command,
    /// Closed in the pool; waits for its operation and cancel to come back, then releases.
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
    /// Its last result is still to be taken: its reply buffer holds that result's strings.
    held: bool = false,
    /// Bytes of the command or login to send, and how many have gone.
    send_len: u32 = 0,
    sent: u32 = 0,
    /// Reply bytes read so far.
    received: u32 = 0,
    /// The command on it: its tag, kind and the values it pushes.
    tag: u64 = 0,
    kind: commands.Kind = .hello,
    pushed: u32 = 0,

    fn busy(slot: *const Slot) bool {
        assert(slot.inbound == null or slot.peer != null);
        assert(slot.cancel == null or slot.phase == .draining);
        return slot.outbound != null or slot.inbound != null;
    }
};

const Waiting = struct {
    tag: u64,
    command: commands.Command,
    deadline: u64,
};

const Ready = struct {
    done: Done,
    /// The slot whose reply buffer the result points into, or null.
    slot: ?u32,
};

pub const Counts = struct {
    connects: u64 = 0,
    connect_failures: u64 = 0,
    logins: u64 = 0,
    login_failures: u64 = 0,
    results: u64 = 0,
    unavailable: u64 = 0,
    timeouts: u64 = 0,
    lost: u64 = 0,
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
        command_buffers: []u8,
        reply_buffers: []u8,
        waiting: [commands_max]Waiting = undefined,
        waiting_head: u32 = 0,
        waiting_count: u32 = 0,
        ready: [commands_max]Ready = undefined,
        ready_head: u32 = 0,
        ready_count: u32 = 0,
        /// Commands submitted and not yet taken from `nextDone`.
        open: u32 = 0,
        values: [values_max]resp3.Value = undefined,
        serial: u64 = 0,
        /// `stop` ran: no slot connects again, and nothing new is submitted.
        stopping: bool = false,
        counts: Counts = .{},

        /// Takes each slot's command and reply buffers, during startup.
        pub fn init(startup: *StartupAllocator, io_type: *IO, table: *connections.Table, settings: Settings) error{OutOfMemory}!Self {
            assert(startup.allocationAllowed());
            assert(settings.username.len > 0 and settings.password.len > 0);
            assert(settings.wait_ns > 0);
            // A connect can't outlive the login it starts.
            assert(settings.timeouts.login_ns <= constants.io_connect_timeout_max_ns);
            settings.address.assertValid();
            const gpa = startup.allocator();
            const command_buffers = try gpa.alloc(u8, @as(usize, settings.size) * message_size);
            errdefer gpa.free(command_buffers);
            const reply_buffers = try gpa.alloc(u8, @as(usize, settings.size) * message_size);
            return .{
                .io = io_type,
                .table = table,
                .settings = settings,
                .pool = .init(settings.size, settings.timeouts),
                .command_buffers = command_buffers,
                .reply_buffers = reply_buffers,
            };
        }

        /// Frees the buffers, during shutdown, once every slot is closed.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            for (self.slots[0..self.settings.size]) |slot| assert(slot.phase == .closed and !slot.held);
            assert(self.command_buffers.len == self.reply_buffers.len);
            gpa.free(self.reply_buffers);
            gpa.free(self.command_buffers);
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

        /// Queues `command` (never a login) to be sent on the next logged-in connection
        /// free; its result comes back from `nextDone` under `tag`. The command's slices
        /// must stay valid until then. Refused at once with `error.QueueFull` while
        /// `commands_max` are open.
        pub fn submit(self: *Self, tag: u64, command: commands.Command, now: u64) SubmitError!void {
            assert(command != .hello);
            assert(!self.stopping); // The caller stops submitting before it stops the driver.
            assert(now <= std.math.maxInt(u64) - self.settings.wait_ns);
            self.assertOpen();
            if (self.open == commands_max) return error.QueueFull;
            const at = (self.waiting_head + self.waiting_count) % commands_max;
            // `endWaits` stops at the first wait not yet over, so waits queue in deadline
            // order: the caller's clock never runs backwards.
            if (self.waiting_count > 0) {
                const last = (at + commands_max - 1) % commands_max;
                assert(self.waiting[last].deadline <= now + self.settings.wait_ns);
            }
            self.waiting[at] = .{ .tag = tag, .command = command, .deadline = now + self.settings.wait_ns };
            self.waiting_count += 1;
            self.open += 1;
            self.assertOpen();
        }

        /// Takes the oldest result waiting, or null when none is. Its strings stay valid
        /// until the next `tick`, which may read into their buffer again.
        pub fn nextDone(self: *Self) ?Done {
            self.assertOpen();
            if (self.ready_count == 0) return null;
            const entry = self.ready[self.ready_head];
            self.ready_head = (self.ready_head + 1) % commands_max;
            self.ready_count -= 1;
            self.open -= 1;
            // Only a parsed reply holds a slot's buffer.
            assert(entry.slot == null or !std.meta.isError(entry.done.result));
            if (entry.slot) |index| {
                assert(self.slots[index].held);
                self.slots[index].held = false;
            }
            self.assertOpen();
            return entry.done;
        }

        /// One tick: close slots whose deadline passed, push drains on, hand waiting
        /// commands to free connections, end those that waited too long, and connect
        /// closed slots whose retry time has come.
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
            index = 0;
            while (index < self.settings.size) : (index += 1) {
                const slot = &self.slots[index];
                // A result just taken frees the buffer: read again. A stopped driver has no
                // slot ready: `stop` closed them all.
                if (slot.phase == .ready and !slot.held and slot.inbound == null) self.arm(index, now);
            }
            self.dispatch(now);
            self.endWaits(now);
            index = 0;
            while (index < self.settings.size) : (index += 1) {
                const slot = &self.slots[index];
                if (slot.phase == .closed and !slot.held and !self.stopping) self.connectSlot(index, now);
            }
            // Every result queued is still open until it is taken.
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

        /// Stops the driver (see the file comment). Results it queues are still taken from
        /// `nextDone`, and `tick` and completions still run until `finished`.
        pub fn stop(self: *Self, now: u64) void {
            assert(!self.stopping);
            self.assertOpen();
            self.stopping = true;
            var ended: u32 = 0;
            while (self.waiting_count > 0) : (ended += 1) {
                assert(ended < commands_max);
                const waiting = self.waiting[self.waiting_head];
                self.waiting_head = (self.waiting_head + 1) % commands_max;
                self.waiting_count -= 1;
                self.counts.unavailable += 1;
                self.finish(null, waiting.tag, error.ConnectionUnavailable);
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
        /// nothing in flight, and every result taken.
        pub fn finished(self: *const Self) bool {
            self.assertOpen();
            assert(self.settings.size <= slots_max);
            if (!self.stopping or self.open > 0) return false;
            for (self.slots[0..self.settings.size]) |slot| {
                if (slot.phase != .closed or slot.held) return false;
            }
            assert(self.waiting_count == 0 and self.ready_count == 0);
            return true;
        }

        pub fn phase(self: *const Self, index: u32) Phase {
            assert(index < self.settings.size);
            assert(self.settings.size <= slots_max);
            return self.slots[index].phase;
        }

        /// Commands waiting for a connection.
        pub fn waitingCount(self: *const Self) u32 {
            assert(self.waiting_count <= self.open);
            assert(self.open <= commands_max);
            return self.waiting_count;
        }

        fn assertOpen(self: *const Self) void {
            assert(self.open <= commands_max);
            var on_slots: u32 = 0;
            for (self.slots[0..self.settings.size]) |slot| on_slots += @intFromBool(slot.phase == .command);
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

        fn commandBuffer(self: *Self, index: u32) []u8 {
            assert(index < self.settings.size);
            assert(self.command_buffers.len == @as(usize, self.settings.size) * message_size);
            return self.command_buffers[index * message_size ..][0..message_size];
        }

        fn replyBuffer(self: *Self, index: u32) []u8 {
            assert(index < self.settings.size);
            assert(self.reply_buffers.len == @as(usize, self.settings.size) * message_size);
            return self.reply_buffers[index * message_size ..][0..message_size];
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
                // Tried again a login timeout from now, as after any failed login.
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
            const hello: commands.Command = .{ .hello = .{
                .username = self.settings.username,
                .password = self.settings.password,
            } };
            // Both are non-empty (`init`) and short, so HELLO encodes.
            const length = commands.encode(self.commandBuffer(index), hello) catch {
                return self.closeSlot(index, now, error.ConnectionLost);
            };
            slot.phase = .login;
            slot.kind = .hello;
            slot.pushed = 0;
            self.arm(index, now);
            if (slot.phase == .login) self.startSend(index, length, now);
        }

        /// Keeps a receive in flight on the slot's connection from the reply buffer's start,
        /// so a reply, or Valkey closing the connection while it idles, is read at once.
        fn arm(self: *Self, index: u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.inbound == null and !slot.held);
            assert(slot.phase == .login or slot.phase == .ready);
            slot.received = 0;
            self.receiveRest(index, now);
        }

        /// Sends the first `length` bytes of the slot's command buffer.
        fn startSend(self: *Self, index: u32, length: u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .login or slot.phase == .command);
            assert(length > 0 and length <= message_size);
            slot.send_len = length;
            slot.sent = 0;
            self.sendRest(index, now);
        }

        fn sendRest(self: *Self, index: u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.sent < slot.send_len);
            const bytes = self.commandBuffer(index)[slot.sent..slot.send_len];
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
            // A reply came before the whole command went: nothing sent asked for it.
            if (slot.phase != .login and slot.phase != .command) return self.closeSlot(index, now, error.ConnectionLost);
            self.sendRest(index, now);
        }

        fn receiveRest(self: *Self, index: u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.received < message_size);
            assert(!slot.held); // Its last result's strings are taken before it reads again.
            const room = message_size - slot.received;
            const buffer = self.replyBuffer(index)[slot.received..][0..@min(room, receive_chunk_max)];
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
            // End of stream, or bytes while idle that nothing asked for: Valkey closed the
            // connection, or broke the protocol.
            if (read == 0 or slot.phase == .ready) return self.closeSlot(index, now, error.ConnectionLost);
            assert(slot.phase == .login or slot.phase == .command);
            assert(read <= message_size - slot.received);
            slot.received += read;
            const input = self.replyBuffer(index)[0..slot.received];
            const reply = resp3.decode(input, &self.values) catch |err| switch (err) {
                error.Incomplete => {
                    if (slot.received == message_size) return self.closeSlot(index, now, error.ConnectionLost);
                    return self.receiveRest(index, now);
                },
                else => return self.closeSlot(index, now, error.ConnectionLost),
            };
            // Bytes past the one reply asked for: nothing sent asked for them.
            if (reply.consumed != slot.received) return self.closeSlot(index, now, error.ConnectionLost);
            const parsed = commands.parse(slot.kind, slot.pushed, self.values[0..reply.count]);
            if (slot.phase == .login) return self.onLogin(index, parsed, now);
            self.onReply(index, parsed, now);
        }

        fn onLogin(self: *Self, index: u32, parsed: commands.ParseError!commands.Result, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .login and slot.inbound == null);
            const result = parsed catch {
                self.counts.login_failures += 1;
                return self.closeSlot(index, now, error.ConnectionLost);
            };
            if (result != .ok) {
                // Refused: a wrong password or user. Tried again a login timeout from now.
                assert(result == .refused);
                self.counts.login_failures += 1;
                return self.closeSlot(index, now, error.ConnectionLost);
            }
            self.pool.connected(index);
            slot.phase = .ready;
            self.counts.logins += 1;
            self.arm(index, now);
        }

        fn onReply(self: *Self, index: u32, parsed: commands.ParseError!commands.Result, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .command and slot.inbound == null);
            assert(self.pool.states[index] == .busy);
            const result = parsed catch |err| switch (err) {
                // A reply of a type the command can't get: the protocol is broken.
                error.ReplyUnexpected => return self.closeSlot(index, now, error.ConnectionLost),
                // Whole, so the connection still follows the protocol.
                error.PushLengthShort => {
                    self.pool.release(index);
                    slot.phase = .ready;
                    self.finish(null, slot.tag, error.PushLengthShort);
                    return self.arm(index, now);
                },
            };
            self.pool.release(index);
            slot.phase = .ready;
            // Read again once the result is taken (`tick`), so its strings stay.
            slot.held = true;
            self.counts.results += 1;
            self.finish(index, slot.tag, result);
        }

        /// Queues a result for `nextDone`; `slot`, when not null, holds its strings.
        fn finish(self: *Self, slot: ?u32, tag: u64, result: CommandError!commands.Result) void {
            assert(self.ready_count < self.open);
            assert(slot == null or self.slots[slot.?].held);
            const at = (self.ready_head + self.ready_count) % commands_max;
            self.ready[at] = .{ .done = .{ .tag = tag, .result = result }, .slot = slot };
            self.ready_count += 1;
        }

        /// Ends the slot's connection after a failure: the command on it, if any, ends with
        /// `reason`, and the slot drains whatever is still in flight, then connects again
        /// once the pool's retry time has come.
        fn closeSlot(self: *Self, index: u32, now: u64, reason: CommandError) void {
            const slot = &self.slots[index];
            assert(slot.cancel == null);
            assert(slot.phase != .closed and slot.phase != .draining);
            if (slot.phase == .command) self.endCommand(index, reason);
            if (self.pool.states[index] != .closed) self.pool.close(index, now);
            slot.phase = .draining;
            if (slot.busy()) self.counts.drains += 1;
            self.pushDrain(index);
            self.finishDrain(index);
        }

        /// The pool closed the slot at its deadline: its command times out, and the
        /// operations in flight are ended through a drop.
        fn onExpired(self: *Self, index: u32) void {
            const slot = &self.slots[index];
            assert(self.pool.states[index] == .closed);
            assert(slot.phase == .connecting or slot.phase == .login or slot.phase == .command);
            // Every phase the pool times keeps an operation in flight between completions.
            assert(slot.busy());
            if (slot.phase == .command) self.endCommand(index, error.TimedOut);
            slot.phase = .draining;
            self.counts.drains += 1;
            self.pushDrain(index);
        }

        fn endCommand(self: *Self, index: u32, reason: CommandError) void {
            const slot = &self.slots[index];
            assert(slot.phase == .command);
            assert(!slot.held);
            switch (reason) {
                error.TimedOut => self.counts.timeouts += 1,
                error.ConnectionLost => self.counts.lost += 1,
                else => unreachable, // Only these end a command on a connection.
            }
            slot.phase = .draining; // Off the command count before the result is queued.
            self.finish(null, slot.tag, reason);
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
            // A result taken from it before it closed may still be held: its buffer stays
            // unread until that result is taken.
            slot.* = .{ .held = slot.held };
        }

        /// Hands waiting commands, oldest first, to logged-in connections with nothing on
        /// them: a receive armed, no send still going, and no result still to be taken.
        fn dispatch(self: *Self, now: u64) void {
            assert(self.waiting_count <= commands_max);
            var index: u32 = 0;
            while (index < self.settings.size and self.waiting_count > 0) : (index += 1) {
                const slot = &self.slots[index];
                if (slot.phase != .ready or slot.held or slot.inbound == null or slot.outbound != null) continue;
                // Ready means idle, so the pool can't refuse the slot.
                assert(self.pool.states[index] == .idle);
                self.pool.acquireSlot(index, now) catch unreachable;
                const waiting = self.waiting[self.waiting_head];
                self.waiting_head = (self.waiting_head + 1) % commands_max;
                self.waiting_count -= 1;
                slot.phase = .command;
                slot.tag = waiting.tag;
                slot.kind = waiting.command;
                slot.pushed = 0;
                self.startCommand(index, waiting.command, now);
            }
            assert(index <= self.settings.size);
        }

        fn startCommand(self: *Self, index: u32, command: commands.Command, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .command and slot.inbound != null);
            assert(self.pool.states[index] == .busy);
            const length = commands.encode(self.commandBuffer(index), command) catch |err| {
                // Never sent: the connection stays as it was, its receive still armed.
                self.pool.release(index);
                slot.phase = .ready;
                return self.finish(null, slot.tag, err);
            };
            slot.pushed = commands.pushedOf(command);
            self.startSend(index, length, now);
        }

        /// Ends every waiting command whose wait has run out, oldest first: they were
        /// queued in deadline order.
        fn endWaits(self: *Self, now: u64) void {
            assert(self.waiting_count <= commands_max);
            var ended: u32 = 0;
            while (ended < commands_max and self.waiting_count > 0) : (ended += 1) {
                const waiting = self.waiting[self.waiting_head];
                if (waiting.deadline > now) break;
                self.waiting_head = (self.waiting_head + 1) % commands_max;
                self.waiting_count -= 1;
                self.counts.unavailable += 1;
                self.finish(null, waiting.tag, error.ConnectionUnavailable);
            }
            assert(ended <= commands_max);
        }
    };
}

test {
    _ = @import("driver_test.zig");
}
