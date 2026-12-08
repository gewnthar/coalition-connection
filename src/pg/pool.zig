//! Postgres connection pool (roadmap core 11): a fixed set of slots with a deadline each.
//!
//! Job:
//!   Track which of at most postgres_connections_max connections are closed, logging in,
//!   idle or running a query, hand an idle one to each query, and close any login or query
//!   that runs past its deadline. The pool does no I/O and owns no buffers: the event loop
//!   opens and closes the sockets the slots stand for, and keeps each slot's buffers and
//!   query beside it, indexed by slot.
//!
//! Inputs:
//!   The pool's size and timeouts at startup; then the loop's calls as its connections log
//!   in, take queries, finish them and fail, each with the monotonic time in nanoseconds.
//!
//! Outputs:
//!   A slot for each login and query, or `error.PoolExhausted` when none is free; and from
//!   `expire`, the slots whose deadline has passed, already closed: the loop closes their
//!   sockets and ends their queries as timed out. A query on a slot that expired never
//!   completes, so each query ends exactly once.
//!
//! Limits (src/constants.zig):
//!   postgres_connections_max, postgres_query_timeout_ns, postgres_login_timeout_ns.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("query.zig");

pub const slots_max: u32 = constants.postgres_connections_max;

pub const Slot = u32;

pub const SlotState = enum(u8) {
    /// No connection: ready for `connect`.
    closed,
    /// Logging in, until `connected`; its deadline is the login timeout.
    connecting,
    /// Logged in and free for `acquire`.
    idle,
    /// Running one query, until `release`; its deadline is the query timeout.
    busy,
};

pub const Timeouts = struct {
    login_ns: u64 = constants.postgres_login_timeout_ns,
    query_ns: u64 = constants.postgres_query_timeout_ns,
};

pub const Error = error{
    /// Every slot is taken: no closed slot to connect, or no idle one to query on.
    PoolExhausted,
};

pub const Pool = struct {
    size: u32,
    timeouts: Timeouts,
    states: [slots_max]SlotState = @splat(.closed),
    /// The time each connecting or busy slot runs out; unused in other states.
    deadlines: [slots_max]u64 = @splat(0),

    pub fn init(size: u32, timeouts: Timeouts) Pool {
        assert(size > 0 and size <= slots_max);
        assert(timeouts.login_ns > 0 and timeouts.query_ns > 0);
        const pool: Pool = .{ .size = size, .timeouts = timeouts };
        assert(pool.count(.closed) == size);
        return pool;
    }

    /// Takes the lowest closed slot to log in on, due by `now` plus the login timeout.
    pub fn connect(self: *Pool, now: u64) Error!Slot {
        assert(now <= std.math.maxInt(u64) - self.timeouts.login_ns);
        const slot = self.find(.closed) orelse return error.PoolExhausted;
        self.states[slot] = .connecting;
        self.deadlines[slot] = now + self.timeouts.login_ns;
        assert(self.deadlines[slot] > now);
        return slot;
    }

    /// The slot's login finished: it is free for queries.
    pub fn connected(self: *Pool, slot: Slot) void {
        assert(slot < self.size);
        assert(self.states[slot] == .connecting);
        self.states[slot] = .idle;
    }

    /// Takes the lowest idle slot for one query, due by `now` plus the query timeout.
    pub fn acquire(self: *Pool, now: u64) Error!Slot {
        assert(now <= std.math.maxInt(u64) - self.timeouts.query_ns);
        const slot = self.find(.idle) orelse return error.PoolExhausted;
        self.states[slot] = .busy;
        self.deadlines[slot] = now + self.timeouts.query_ns;
        assert(self.deadlines[slot] > now);
        return slot;
    }

    /// The slot's query reached its ReadyForQuery in time, with `status`. Only a
    /// connection outside any transaction is free again: one left in a transaction, open
    /// or failed, would run the next query inside it, so it is closed instead (Postgres
    /// rolls the transaction back) and the caller closes its socket. Returns whether the
    /// slot was kept.
    pub fn release(self: *Pool, slot: Slot, status: query.TransactionStatus) bool {
        assert(slot < self.size);
        assert(self.states[slot] == .busy);
        self.deadlines[slot] = 0;
        const kept = status == .idle;
        self.states[slot] = if (kept) .idle else .closed;
        assert(self.states[slot] != .busy);
        return kept;
    }

    /// The slot's connection failed or was closed: a refused login, a protocol error, a
    /// closed socket. Closing a slot that is already closed is a bug.
    pub fn close(self: *Pool, slot: Slot) void {
        assert(slot < self.size);
        assert(self.states[slot] != .closed);
        self.states[slot] = .closed;
        self.deadlines[slot] = 0;
    }

    /// Closes every connecting or busy slot whose deadline is at or before `now`, writes
    /// each into `expired` in slot order, and returns how many there were.
    pub fn expire(self: *Pool, now: u64, expired: *[slots_max]Slot) u32 {
        assert(self.size <= slots_max);
        var found: u32 = 0;
        for (0..self.size) |index| {
            const timed = self.states[index] == .connecting or self.states[index] == .busy;
            if (!timed or self.deadlines[index] > now) continue;
            self.states[index] = .closed;
            self.deadlines[index] = 0;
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
        assert(self.size <= slots_max);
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
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const timeouts_test: Timeouts = .{ .login_ns = 100, .query_ns = 10 };

test "pool: a query takes the lowest idle slot and gives it back" {
    var pool: Pool = .init(3, timeouts_test);
    for (0..3) |index| {
        const slot = try pool.connect(0);
        try testing.expectEqual(@as(Slot, @intCast(index)), slot);
        pool.connected(slot);
    }
    try testing.expectEqual(@as(Slot, 0), try pool.acquire(5));
    try testing.expectEqual(@as(Slot, 1), try pool.acquire(5));
    try testing.expectEqual(@as(u64, 15), pool.deadline(1));
    try testing.expect(pool.release(0, .idle));
    try testing.expectEqual(@as(Slot, 0), try pool.acquire(6));
    try testing.expectEqual(@as(u32, 2), pool.count(.busy));
    try testing.expectEqual(@as(u32, 1), pool.count(.idle));
}

test "pool: a full pool refuses another query or login, and takes one once a slot frees" {
    var pool: Pool = .init(2, timeouts_test);
    pool.connected(try pool.connect(0));
    try testing.expectEqual(@as(Slot, 1), try pool.connect(0));
    try testing.expectError(error.PoolExhausted, pool.connect(0));
    _ = try pool.acquire(0);
    // Slot 1 is still logging in, so it can't take a query.
    try testing.expectError(error.PoolExhausted, pool.acquire(0));
    pool.connected(1);
    try testing.expectEqual(@as(Slot, 1), try pool.acquire(0));
    try testing.expectError(error.PoolExhausted, pool.acquire(0));
    pool.close(0);
    try testing.expectEqual(@as(Slot, 0), try pool.connect(1));
}

test "pool: a deadline expires at its instant, not a nanosecond before" {
    var pool: Pool = .init(2, timeouts_test);
    pool.connected(try pool.connect(0));
    _ = try pool.connect(0); // Slot 1 logs in, due at 100.
    _ = try pool.acquire(50); // Slot 0 queries, due at 60.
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

test "pool: idle and closed slots never expire, and expired slots come out in order" {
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
    // A released slot's old deadline is gone with its query.
    const slot = try pool.acquire(2_000_000);
    try testing.expectEqual(@as(Slot, 2), slot);
    try testing.expect(pool.release(slot, .idle));
    try testing.expectEqual(@as(u32, 0), pool.expire(3_000_000, &expired));
}

test "pool: a connection left in a transaction is closed, not handed to the next query" {
    var pool: Pool = .init(1, timeouts_test);
    pool.connected(try pool.connect(0));
    for ([_]query.TransactionStatus{ .in_transaction, .failed }) |status| {
        const slot = try pool.acquire(0);
        try testing.expect(!pool.release(slot, status));
        try testing.expectEqual(SlotState.closed, pool.states[slot]);
        try testing.expectError(error.PoolExhausted, pool.acquire(0));
        pool.connected(try pool.connect(0));
    }
}
