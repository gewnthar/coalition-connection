//! Valkey connection pool (roadmap core 14): a fixed set of slots with a deadline each.
//!
//! Job:
//!   Track which of the command connections are closed, logging in, idle or waiting for a
//!   reply, hand an idle one to each command, and close any login or command that runs past
//!   its deadline. The pool's size is set at startup, at most slots_max: one of Valkey's
//!   valkey_connections_max connections stays for pub/sub. The pool does no I/O and owns no
//!   buffers: the event loop opens and closes the sockets the slots stand for, and keeps
//!   each slot's buffers and command beside it, indexed by slot.
//!
//! Inputs:
//!   The pool's size and timeouts at startup; then the loop's calls as its connections log
//!   in, take commands, get their replies and fail, each with the monotonic time in
//!   nanoseconds.
//!
//! Outputs:
//!   A slot for each login and command, or `error.PoolExhausted` when none is free; and
//!   from `expire`, the slots whose deadline has passed, already closed: the loop closes
//!   their sockets and ends their commands as timed out. A command on a slot that expired
//!   never completes, so each command ends exactly once. A closed slot may log in again
//!   only a login timeout after it closed, so a wrong password or a dead server costs one
//!   login per slot per login timeout, not one per tick.
//!
//! Limits (src/constants.zig):
//!   valkey_connections_max, valkey_command_timeout_ns, valkey_login_timeout_ns.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

/// Command connections: every Valkey connection but the one pub/sub keeps.
pub const slots_max: u32 = constants.valkey_connections_max - 1;

pub const Slot = u32;

pub const SlotState = enum(u8) {
    /// No connection: ready for `connect`.
    closed,
    /// Logging in, until `connected`; its deadline is the login timeout.
    connecting,
    /// Logged in and free for `acquire`.
    idle,
    /// Waiting for one command's reply, until `release`; its deadline is the command timeout.
    busy,
};

pub const Timeouts = struct {
    login_ns: u64 = constants.valkey_login_timeout_ns,
    command_ns: u64 = constants.valkey_command_timeout_ns,
};

pub const Error = error{
    /// Every slot is taken: no closed slot to connect, or no idle one to send on.
    PoolExhausted,
};

pub const Pool = struct {
    size: u32,
    timeouts: Timeouts,
    states: [slots_max]SlotState = @splat(.closed),
    /// The time each connecting or busy slot runs out; unused in other states.
    deadlines: [slots_max]u64 = @splat(0),
    /// The earliest time each closed slot may log in again; unused in other states.
    retry_at: [slots_max]u64 = @splat(0),

    pub fn init(size: u32, timeouts: Timeouts) Pool {
        assert(size > 0 and size <= slots_max);
        assert(timeouts.login_ns > 0 and timeouts.command_ns > 0);
        // A command gets less time than a login, as constants.zig's defaults do.
        assert(timeouts.command_ns <= timeouts.login_ns);
        return .{ .size = size, .timeouts = timeouts };
    }

    /// Takes the lowest closed slot whose retry time has come to log in on, due by `now`
    /// plus the login timeout.
    pub fn connect(self: *Pool, now: u64) Error!Slot {
        assert(now <= std.math.maxInt(u64) - self.timeouts.login_ns);
        const slot = self.findClosed(now) orelse return error.PoolExhausted;
        assert(self.retry_at[slot] <= now);
        self.states[slot] = .connecting;
        self.deadlines[slot] = now + self.timeouts.login_ns;
        assert(self.deadlines[slot] > now);
        return slot;
    }

    /// Logs in on `slot`, as `connect` does, when it is closed and its retry time has come;
    /// otherwise returns `error.PoolExhausted` and changes nothing. For a caller that picks
    /// its own slots, such as one still finishing a closed slot's socket.
    pub fn connectSlot(self: *Pool, slot: Slot, now: u64) Error!void {
        assert(slot < self.size);
        assert(now <= std.math.maxInt(u64) - self.timeouts.login_ns);
        if (self.states[slot] != .closed or self.retry_at[slot] > now) return error.PoolExhausted;
        self.states[slot] = .connecting;
        self.deadlines[slot] = now + self.timeouts.login_ns;
        assert(self.deadlines[slot] > now);
    }

    /// Takes `slot` for one command, as `acquire` does, when it is idle; otherwise returns
    /// `error.PoolExhausted` and changes nothing.
    pub fn acquireSlot(self: *Pool, slot: Slot, now: u64) Error!void {
        assert(slot < self.size);
        assert(now <= std.math.maxInt(u64) - self.timeouts.command_ns);
        if (self.states[slot] != .idle) return error.PoolExhausted;
        self.states[slot] = .busy;
        self.deadlines[slot] = now + self.timeouts.command_ns;
        assert(self.deadlines[slot] > now);
    }

    /// The slot's login was accepted: it is free for commands.
    pub fn connected(self: *Pool, slot: Slot) void {
        assert(slot < self.size);
        assert(self.states[slot] == .connecting);
        self.states[slot] = .idle;
        self.deadlines[slot] = 0;
    }

    /// Takes the lowest idle slot for one command, due by `now` plus the command timeout.
    pub fn acquire(self: *Pool, now: u64) Error!Slot {
        assert(now <= std.math.maxInt(u64) - self.timeouts.command_ns);
        const slot = self.find(.idle) orelse return error.PoolExhausted;
        self.states[slot] = .busy;
        self.deadlines[slot] = now + self.timeouts.command_ns;
        assert(self.deadlines[slot] > now);
        return slot;
    }

    /// The slot's reply arrived in time and parsed: it is free again. A reply the server
    /// refused still leaves the connection usable; one that broke the protocol doesn't,
    /// and the caller calls `close` instead.
    pub fn release(self: *Pool, slot: Slot) void {
        assert(slot < self.size);
        assert(self.states[slot] == .busy);
        self.states[slot] = .idle;
        self.deadlines[slot] = 0;
    }

    /// The slot's connection failed or was closed at `now`: a refused login, a protocol
    /// error, a closed socket. It may log in again a login timeout later. Closing a slot
    /// that is already closed is a bug.
    pub fn close(self: *Pool, slot: Slot, now: u64) void {
        assert(slot < self.size);
        assert(self.states[slot] != .closed);
        assert(now <= std.math.maxInt(u64) - self.timeouts.login_ns);
        self.states[slot] = .closed;
        self.deadlines[slot] = 0;
        self.retry_at[slot] = now + self.timeouts.login_ns;
    }

    /// Closes every connecting or busy slot whose deadline is at or before `now`, writes
    /// each into `expired` in slot order, and returns how many there were.
    pub fn expire(self: *Pool, now: u64, expired: *[slots_max]Slot) u32 {
        assert(self.size > 0 and self.size <= slots_max);
        assert(now <= std.math.maxInt(u64) - self.timeouts.login_ns);
        var found: u32 = 0;
        for (0..self.size) |index| {
            const timed = self.states[index] == .connecting or self.states[index] == .busy;
            if (!timed or self.deadlines[index] > now) continue;
            self.states[index] = .closed;
            self.deadlines[index] = 0;
            self.retry_at[index] = now + self.timeouts.login_ns;
            expired[found] = @intCast(index);
            found += 1;
        }
        assert(found <= self.size);
        return found;
    }

    /// The slot's deadline, while it is connecting or busy.
    pub fn deadline(self: *const Pool, slot: Slot) u64 {
        assert(slot < self.size);
        assert(self.states[slot] == .connecting or self.states[slot] == .busy);
        return self.deadlines[slot];
    }

    pub fn count(self: *const Pool, state: SlotState) u32 {
        assert(self.size > 0 and self.size <= slots_max);
        var total: u32 = 0;
        for (self.states[0..self.size]) |each| total += @intFromBool(each == state);
        assert(total <= self.size);
        return total;
    }

    fn find(self: *const Pool, state: SlotState) ?Slot {
        assert(self.size > 0);
        assert(self.size <= slots_max);
        for (self.states[0..self.size], 0..) |each, index| {
            if (each == state) return @intCast(index);
        }
        return null;
    }

    fn findClosed(self: *const Pool, now: u64) ?Slot {
        assert(self.size > 0);
        assert(self.size <= slots_max);
        for (self.states[0..self.size], 0..) |each, index| {
            if (each == .closed and self.retry_at[index] <= now) return @intCast(index);
        }
        return null;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const timeouts_test: Timeouts = .{ .login_ns = 100, .command_ns = 10 };

test "valkey pool: one connection stays out of the pool for pub/sub" {
    try testing.expectEqual(constants.valkey_connections_max - 1, slots_max);
    var pool: Pool = .init(slots_max, timeouts_test);
    for (0..slots_max) |_| _ = try pool.connect(0);
    try testing.expectError(error.PoolExhausted, pool.connect(0));
}

test "valkey pool: a command takes the lowest idle slot and gives it back" {
    var pool: Pool = .init(3, timeouts_test);
    for (0..3) |index| {
        const slot = try pool.connect(0);
        try testing.expectEqual(@as(Slot, @intCast(index)), slot);
        pool.connected(slot);
    }
    try testing.expectEqual(@as(Slot, 0), try pool.acquire(5));
    try testing.expectEqual(@as(Slot, 1), try pool.acquire(5));
    try testing.expectEqual(@as(u64, 15), pool.deadline(1));
    pool.release(0);
    try testing.expectEqual(@as(Slot, 0), try pool.acquire(6));
    try testing.expectEqual(@as(u32, 2), pool.count(.busy));
    try testing.expectEqual(@as(u32, 1), pool.count(.idle));
}

test "valkey pool: a full pool refuses another command or login, and takes one once a slot frees" {
    var pool: Pool = .init(2, timeouts_test);
    pool.connected(try pool.connect(0));
    try testing.expectEqual(@as(Slot, 1), try pool.connect(0));
    try testing.expectError(error.PoolExhausted, pool.connect(0));
    _ = try pool.acquire(0);
    // Slot 1 is still logging in, so it can't take a command.
    try testing.expectError(error.PoolExhausted, pool.acquire(0));
    pool.connected(1);
    try testing.expectEqual(@as(Slot, 1), try pool.acquire(0));
    try testing.expectError(error.PoolExhausted, pool.acquire(0));
    pool.close(0, 1);
    // A login timeout passes before the closed slot logs in again.
    try testing.expectError(error.PoolExhausted, pool.connect(100));
    try testing.expectEqual(@as(Slot, 0), try pool.connect(101));
}

test "valkey pool: a closed or expired slot waits a login timeout before logging in again" {
    var pool: Pool = .init(2, timeouts_test);
    _ = try pool.connect(0); // Slot 0, due at 100.
    pool.close(try pool.connect(0), 5); // Slot 1 refused at 5: may retry at 105.
    var expired: [slots_max]Slot = undefined;
    try testing.expectEqual(@as(u32, 1), pool.expire(100, &expired)); // Slot 0: retry at 200.
    try testing.expectError(error.PoolExhausted, pool.connect(104));
    try testing.expectEqual(@as(Slot, 1), try pool.connect(105));
    try testing.expectError(error.PoolExhausted, pool.connect(199));
    try testing.expectEqual(@as(Slot, 0), try pool.connect(200));
}

test "valkey pool: a deadline expires at its instant, not a nanosecond before" {
    var pool: Pool = .init(2, timeouts_test);
    pool.connected(try pool.connect(0));
    _ = try pool.connect(0); // Slot 1 logs in, due at 100.
    _ = try pool.acquire(50); // Slot 0 waits for a reply, due at 60.
    var expired: [slots_max]Slot = undefined;
    try testing.expectEqual(@as(u32, 0), pool.expire(59, &expired));
    try testing.expectEqual(SlotState.busy, pool.states[0]);
    try testing.expectEqual(@as(u32, 1), pool.expire(60, &expired));
    try testing.expectEqual(@as(Slot, 0), expired[0]);
    try testing.expectEqual(SlotState.closed, pool.states[0]);
    try testing.expectEqual(@as(u32, 0), pool.expire(99, &expired));
    try testing.expectEqual(@as(u32, 1), pool.expire(100, &expired));
    try testing.expectEqual(@as(Slot, 1), expired[0]);
    try testing.expectEqual(@as(u32, 2), pool.count(.closed));
}

test "valkey pool: idle and closed slots never expire, and expired slots come out in order" {
    var pool: Pool = .init(4, timeouts_test);
    for (0..3) |_| pool.connected(try pool.connect(0));
    _ = try pool.acquire(0); // Slot 0, due at 10.
    _ = try pool.acquire(0); // Slot 1, due at 10.
    var expired: [slots_max]Slot = undefined;
    // Slot 2 idles and slot 3 is closed, long past any deadline.
    try testing.expectEqual(@as(u32, 2), pool.expire(1_000_000, &expired));
    try testing.expectEqual([2]Slot{ 0, 1 }, expired[0..2].*);
    try testing.expectEqual(SlotState.idle, pool.states[2]);
    try testing.expectEqual(SlotState.closed, pool.states[3]);
    // A released slot's old deadline is gone with its command.
    const slot = try pool.acquire(2_000_000);
    try testing.expectEqual(@as(Slot, 2), slot);
    pool.release(slot);
    try testing.expectEqual(@as(u32, 0), pool.expire(3_000_000, &expired));
}

test "valkey pool: a chosen slot logs in or takes a command only in the right state and time" {
    var pool: Pool = .init(3, timeouts_test);
    // Slot 2 first: the caller picks, not the pool.
    try pool.connectSlot(2, 0);
    try testing.expectEqual(SlotState.connecting, pool.states[2]);
    try testing.expectEqual(@as(u64, 100), pool.deadline(2));
    try testing.expectError(error.PoolExhausted, pool.connectSlot(2, 0));
    try testing.expectError(error.PoolExhausted, pool.acquireSlot(2, 0)); // Still logging in.
    pool.connected(2);
    try testing.expectError(error.PoolExhausted, pool.acquireSlot(1, 0)); // Closed.
    try pool.acquireSlot(2, 7);
    try testing.expectEqual(@as(u64, 17), pool.deadline(2));
    try testing.expectError(error.PoolExhausted, pool.acquireSlot(2, 7)); // Busy.
    pool.close(2, 10);
    // Closed at 10: it may log in again at 110, not a nanosecond before.
    try testing.expectError(error.PoolExhausted, pool.connectSlot(2, 109));
    try testing.expectEqual(SlotState.closed, pool.states[2]);
    try pool.connectSlot(2, 110);
    try testing.expectEqual(@as(u32, 1), pool.count(.connecting));
}
