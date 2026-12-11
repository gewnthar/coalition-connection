//! Tests for driver.zig, against a hand-driven I/O type: each test submits through the
//! driver, then completes the operations it chose, one by one, in the order it chose.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const connections = @import("../live/connections.zig");
const commands = @import("commands.zig");
const driver_type = @import("driver.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;

const hello_accepted = "%2\r\n$6\r\nserver\r\n$6\r\nvalkey\r\n$5\r\nproto\r\n:3\r\n";
const hello_refused = "-WRONGPASS invalid username-password pair\r\n";
const address = io.Address.ipv4(.{ 127, 0, 0, 1 }, 6379);
const timeouts: @import("pool.zig").Timeouts = .{ .login_ns = 100, .command_ns = 10 };

/// An I/O type the test completes by hand. Peer operations are counted on the table, as
/// the real types count them.
const Hand = struct {
    table: *connections.Table,
    pending: [pending_max]io.Submission = undefined,
    pending_count: u32 = 0,
    refuse: bool = false,
    drops: u32 = 0,
    drops_exhausted: bool = false,
    sockets: io.Socket = 100,

    const pending_max = 16;

    pub fn submit(self: *Hand, submission: io.Submission) io.SubmitError!void {
        assert(self.pending_count < pending_max);
        io.real.assertOperationBytes(submission.operation);
        if (io.operationPeer(submission.operation)) |peer| self.table.assertRoomFor(peer, submission.operation);
        if (self.refuse) return error.QueueFull;
        self.table.operationSubmitted(submission.operation);
        self.pending[self.pending_count] = submission;
        self.pending_count += 1;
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

const Fixture = struct {
    startup: StartupAllocator,
    gpa: std.mem.Allocator,
    table: connections.Table,
    hand: Hand,
    driver: Driver,

    fn setUp(self: *Fixture, size: u32) !void {
        const buffers: u64 = @as(u64, size) * 2 * constants.valkey_message_size_max;
        self.startup = .init(testing.allocator, buffers + 8 * connections.entry_bytes);
        self.gpa = self.startup.allocator();
        self.table = try connections.Table.initReserved(self.gpa, 8, 4);
        self.hand = .{ .table = &self.table };
        self.driver = try Driver.init(&self.startup, &self.hand, &self.table, .{
            .address = address,
            .username = "app",
            .password = "secret",
            .size = size,
            .timeouts = timeouts,
            .wait_ns = 30,
        });
        self.startup.finishStartup();
    }

    fn tearDown(self: *Fixture) void {
        self.startup.beginShutdown();
        self.driver.deinit(self.gpa);
        self.table.deinit(self.gpa);
    }

    fn complete(self: *Fixture, submission: io.Submission, result: io.Result, now: u64) void {
        if (io.operationPeer(submission.operation) != null) self.table.operationCompleted(submission.operation);
        self.driver.onCompletion(.{ .id = submission.id, .result = result }, now);
    }

    /// Completes a pending send whole, then answers the receive it leads to with `reply`.
    fn answer(self: *Fixture, reply: []const u8, now: u64) []const u8 {
        const send = self.hand.take(.send);
        const bytes = send.operation.send.bytes;
        self.complete(send, .{ .send = @intCast(bytes.len) }, now);
        const receive = self.hand.take(.receive);
        @memcpy(receive.operation.receive.buffer[0..reply.len], reply);
        self.complete(receive, .{ .receive = @intCast(reply.len) }, now);
        return bytes;
    }

    /// Connects and logs in slot 0 at `now`.
    fn logIn(self: *Fixture, now: u64) !void {
        self.driver.tick(now);
        const connect = self.hand.take(.connect);
        try testing.expectEqual(@as(u64, 100), connect.operation.connect.timeout_ns);
        self.complete(connect, .{ .connect = self.hand.connected() }, now);
        const hello = self.answer(hello_accepted, now);
        try testing.expectEqualStrings("*5\r\n$5\r\nHELLO\r\n$1\r\n3\r\n$4\r\nAUTH\r\n$3\r\napp\r\n$6\r\nsecret\r\n", hello);
        try testing.expectEqual(driver_type.Phase.ready, self.driver.phase(0));
    }
};

test "valkey driver: connects, logs in, and returns a command's reply under its tag" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    try f.driver.submit(7, .{ .get = "session:1" }, 1);
    try testing.expectEqual(@as(?driver_type.Done, null), f.driver.nextDone());
    f.driver.tick(1);
    const sent = f.answer("$5\r\nvalue\r\n", 2);
    try testing.expectEqualStrings("*2\r\n$3\r\nGET\r\n$9\r\nsession:1\r\n", sent);
    const done = f.driver.nextDone().?;
    try testing.expectEqual(@as(u64, 7), done.tag);
    try testing.expectEqualStrings("value", (try done.result).value.?);
    try testing.expectEqual(@as(?driver_type.Done, null), f.driver.nextDone());
    try testing.expectEqual(@as(u64, 1), f.driver.counts.logins);
    // A failed send loses its command; the receive still armed is dropped, then released.
    try f.driver.submit(8, .{ .del = "k" }, 3);
    f.driver.tick(3);
    const send = f.hand.take(.send);
    f.complete(send, .{ .send = error.PeerDown }, 4);
    try testing.expectError(error.ConnectionLost, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.draining, f.driver.phase(0));
    try testing.expectEqual(@as(u32, 1), f.hand.drops);
    f.complete(f.hand.take(.receive), .{ .receive = 0 }, 4);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u32, 0), f.table.count());
}

test "valkey driver: a reply split over receives is read whole, and a short send is finished" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    try f.driver.submit(1, .{ .set = .{ .key = "k", .value = "v", .seconds = 60 } }, 0);
    f.driver.tick(0);
    const first = f.hand.take(.send);
    const length: u32 = @intCast(first.operation.send.bytes.len);
    f.complete(first, .{ .send = 3 }, 1);
    const rest = f.hand.take(.send);
    try testing.expectEqual(length - 3, @as(u32, @intCast(rest.operation.send.bytes.len)));
    f.complete(rest, .{ .send = length - 3 }, 1);
    const head = f.hand.take(.receive);
    @memcpy(head.operation.receive.buffer[0..2], "+O");
    f.complete(head, .{ .receive = 2 }, 2);
    try testing.expectEqual(@as(?driver_type.Done, null), f.driver.nextDone());
    const tail = f.hand.take(.receive);
    @memcpy(tail.operation.receive.buffer[0..3], "K\r\n");
    f.complete(tail, .{ .receive = 3 }, 3);
    try testing.expectEqual(commands.Result.ok, try f.driver.nextDone().?.result);
    // The result is taken, so the next tick arms a receive; Valkey closing the idle
    // connection closes the slot at once, with no command lost.
    try testing.expectEqual(@as(u32, 0), f.hand.pending_count);
    f.driver.tick(4);
    f.complete(f.hand.take(.receive), .{ .receive = 0 }, 5);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(?driver_type.Done, null), f.driver.nextDone());
    try testing.expectEqual(@as(u32, 0), f.table.count());
}

test "valkey driver: a command with no connection free within the wait ends as unavailable" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    f.hand.refuse = true; // Valkey's address can't even be tried.
    try f.driver.submit(3, .{ .get = "k" }, 0);
    f.driver.tick(29);
    try testing.expectEqual(@as(?driver_type.Done, null), f.driver.nextDone());
    f.driver.tick(30);
    const done = f.driver.nextDone().?;
    try testing.expectEqual(@as(u64, 3), done.tag);
    try testing.expectError(error.ConnectionUnavailable, done.result);
    // The refused connect closed the slot until a login timeout passed.
    try testing.expectEqual(@as(u64, 1), f.driver.counts.submit_refused);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
}

test "valkey driver: a refused login closes the slot, which connects again a login timeout later" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    f.driver.tick(0);
    f.complete(f.hand.take(.connect), .{ .connect = f.hand.connected() }, 0);
    _ = f.answer(hello_refused, 5);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u64, 1), f.driver.counts.login_failures);
    try testing.expectEqual(@as(u32, 0), f.table.count());
    f.driver.tick(104);
    try testing.expectEqual(@as(u32, 0), f.hand.pending_count);
    f.driver.tick(105);
    const again = f.hand.take(.connect);
    try testing.expectEqual(driver_type.Phase.connecting, f.driver.phase(0));
    // A failed connect closes it the same way.
    f.complete(again, .{ .connect = error.Refused }, 106);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u64, 1), f.driver.counts.connect_failures);
}

test "valkey driver: a command past its deadline times out, its connection drains and connects again" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    try f.driver.submit(4, .{ .get = "k" }, 0);
    f.driver.tick(0);
    const send = f.hand.take(.send);
    f.complete(send, .{ .send = @intCast(send.operation.send.bytes.len) }, 1);
    f.driver.tick(9);
    try testing.expectEqual(@as(?driver_type.Done, null), f.driver.nextDone());
    f.hand.drops_exhausted = true; // Every drop fails, so once they run out a cancel goes.
    f.driver.tick(10);
    try testing.expectError(error.TimedOut, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.draining, f.driver.phase(0));
    // One drop a tick, never two: the last allowed failure sends the cancel.
    var tick: u64 = 11;
    while (tick < 10 + constants.io_drop_attempts_max) : (tick += 1) f.driver.tick(tick);
    try testing.expectEqual(constants.io_drop_attempts_max, f.hand.drops);
    try testing.expectEqual(@as(u64, 1), f.driver.counts.cancels);
    const cancel = f.hand.take(.cancel);
    const receive = f.hand.take(.receive);
    f.complete(receive, .{ .receive = error.Canceled }, 11);
    try testing.expectEqual(@as(u32, 1), f.table.count()); // The cancel is still out.
    f.complete(cancel, .{ .cancel = 1 }, 11);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u32, 0), f.table.count());
    try testing.expectEqual(@as(u64, 1), f.driver.counts.drains);
    f.driver.tick(110);
    try testing.expectEqual(driver_type.Phase.connecting, f.driver.phase(0));
    f.complete(f.hand.take(.connect), .{ .connect = error.TimedOut }, 111);
}

test "valkey driver: a result's strings stay until it is taken, and bytes past a reply close the connection" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    try f.driver.submit(5, .{ .get = "a" }, 0);
    try f.driver.submit(6, .{ .get = "b" }, 0);
    f.driver.tick(0);
    _ = f.answer("$1\r\nx\r\n", 1);
    // The second waits: the first's value still points into the reply buffer.
    f.driver.tick(1);
    try testing.expectEqual(@as(u32, 1), f.driver.waitingCount());
    try testing.expectEqual(@as(u32, 0), f.hand.pending_count);
    try testing.expectEqualStrings("x", (try f.driver.nextDone().?.result).value.?);
    f.driver.tick(2);
    _ = f.answer("$1\r\ny\r\n+OK\r\n", 3);
    try testing.expectError(error.ConnectionLost, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
}

test "valkey driver: a full line refuses at once, an invalid command never goes, and ids are told apart" {
    var f: Fixture = undefined;
    try f.setUp(2);
    defer f.tearDown();
    var tag: u64 = 0;
    while (tag < driver_type.commands_max) : (tag += 1) try f.driver.submit(tag, .{ .get = "k" }, 0);
    try testing.expectError(error.QueueFull, f.driver.submit(tag, .{ .get = "k" }, 0));
    try testing.expect(Driver.owns((1 << 16) | driver_type.id_index_first));
    try testing.expect(Driver.owns((1 << 16) | (driver_type.id_index_first + 1)));
    try testing.expect(!Driver.owns((1 << 16) | 5));
    try testing.expect(!Driver.owns((1 << 16) | std.math.maxInt(u16)));
    f.driver.tick(30); // Every wait runs out: nothing logged in.
    var ended: u32 = 0;
    while (f.driver.nextDone()) |done| : (ended += 1) try testing.expectError(error.ConnectionUnavailable, done.result);
    try testing.expectEqual(driver_type.commands_max, ended);
    for (0..2) |_| f.complete(f.hand.take(.connect), .{ .connect = error.Unreachable }, 31);
    try testing.expectEqual(@as(u64, 2), f.driver.counts.connect_failures);
}

test "valkey driver: an empty key is refused by the encoder and the connection stays logged in" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    try f.driver.submit(9, .{ .get = "" }, 0);
    f.driver.tick(0);
    try testing.expectError(error.KeyInvalid, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.ready, f.driver.phase(0));
    // Nothing was sent: only the receive armed at login waits.
    try testing.expectEqual(@as(u32, 1), f.hand.pending_count);
    // Bytes on an idle connection, which nothing asked for, close it.
    const receive = f.hand.take(.receive);
    @memcpy(receive.operation.receive.buffer[0..5], "+OK\r\n");
    f.complete(receive, .{ .receive = 5 }, 1);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u32, 0), f.table.count());
}

test "valkey driver: a login past its deadline drains, and a connect that lands while draining is released" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    f.driver.tick(0);
    const connect = f.hand.take(.connect);
    // The pool's login deadline passes with the connect still out.
    f.driver.tick(100);
    try testing.expectEqual(driver_type.Phase.draining, f.driver.phase(0));
    f.complete(connect, .{ .connect = f.hand.connected() }, 100);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u32, 0), f.table.count());
    // Next login: connected, HELLO out, but no answer by the deadline.
    f.driver.tick(200);
    f.complete(f.hand.take(.connect), .{ .connect = f.hand.connected() }, 200);
    const hello = f.hand.take(.send);
    f.complete(hello, .{ .send = @intCast(hello.operation.send.bytes.len) }, 201);
    f.driver.tick(300);
    try testing.expectEqual(driver_type.Phase.draining, f.driver.phase(0));
    try testing.expectEqual(@as(u32, 1), f.hand.drops);
    f.complete(f.hand.take(.receive), .{ .receive = 0 }, 300);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u64, 2), f.driver.counts.drains);
}

test "valkey driver: a reply before a short send's completion closes the connection" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    try f.driver.submit(11, .{ .get = "k" }, 0);
    f.driver.tick(0);
    const send = f.hand.take(.send);
    // The reply's receive is handed over first; the send then reports it went short.
    const receive = f.hand.take(.receive);
    @memcpy(receive.operation.receive.buffer[0..5], "_\r\n+X");
    f.complete(receive, .{ .receive = 3 }, 1);
    try testing.expectEqual(@as(?[]const u8, null), (try f.driver.nextDone().?.result).value);
    f.complete(send, .{ .send = 2 }, 1);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u32, 0), f.table.count());
}

test "valkey driver: a short push keeps the connection, a reply of the wrong type loses it" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    const values = [_][]const u8{ "a", "b" };
    try f.driver.submit(12, .{ .push = .{ .side = .left, .key = "q", .values = &values } }, 0);
    try f.driver.submit(13, .{ .get = "k" }, 0);
    f.driver.tick(0);
    _ = f.answer(":1\r\n", 1);
    try testing.expectError(error.PushLengthShort, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.ready, f.driver.phase(0));
    f.driver.tick(2);
    _ = f.answer(":7\r\n", 3);
    try testing.expectError(error.ConnectionLost, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
}

test "valkey driver: a long reply is read in chunks the I/O types take" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    try f.driver.submit(14, .{ .get = "k" }, 0);
    f.driver.tick(0);
    const send = f.hand.take(.send);
    f.complete(send, .{ .send = @intCast(send.operation.send.bytes.len) }, 1);
    // A value one byte longer than a receive takes: its head and the first chunk.
    const length = constants.http_request_size_max + 1;
    const head = std.fmt.comptimePrint("${d}\r\n", .{length});
    const first = f.hand.take(.receive);
    try testing.expectEqual(@as(usize, constants.http_request_size_max), first.operation.receive.buffer.len);
    @memcpy(first.operation.receive.buffer[0..head.len], head);
    @memset(first.operation.receive.buffer[head.len..], 'x');
    f.complete(first, .{ .receive = constants.http_request_size_max }, 2);
    try testing.expectEqual(@as(?driver_type.Done, null), f.driver.nextDone());
    const rest = f.hand.take(.receive);
    const left = head.len + length + 2 - constants.http_request_size_max;
    @memset(rest.operation.receive.buffer[0 .. left - 2], 'x');
    @memcpy(rest.operation.receive.buffer[left - 2 .. left], "\r\n");
    f.complete(rest, .{ .receive = @intCast(left) }, 2);
    const value = (try f.driver.nextDone().?.result).value.?;
    try testing.expectEqual(@as(usize, length), value.len);
    // Valkey goes away while idle: the slot closes with no command lost.
    f.driver.tick(3);
    f.complete(f.hand.take(.receive), .{ .receive = error.PeerDown }, 3);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
}

test "valkey driver: stop ends waiting and running commands, closes every slot and connects none again" {
    var f: Fixture = undefined;
    try f.setUp(2);
    defer f.tearDown();
    try f.logIn(0);
    // Slot 1 is still connecting when the stop comes.
    const connecting = f.hand.take(.connect);
    try f.driver.submit(1, .{ .get = "a" }, 1);
    f.driver.tick(1);
    try f.driver.submit(2, .{ .get = "b" }, 1);
    try testing.expect(!f.driver.finished());
    f.driver.stop(2);
    // The command waiting for a connection ends first, then the one on slot 0.
    try testing.expectError(error.ConnectionUnavailable, f.driver.nextDone().?.result);
    try testing.expectError(error.ConnectionLost, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.draining, f.driver.phase(0));
    try testing.expectEqual(driver_type.Phase.draining, f.driver.phase(1));
    try testing.expect(!f.driver.finished());
    // The send and receive on slot 0 come back, and the connect lands while draining.
    f.complete(f.hand.take(.send), .{ .send = error.Canceled }, 3);
    f.complete(f.hand.take(.receive), .{ .receive = error.Canceled }, 3);
    f.complete(connecting, .{ .connect = f.hand.connected() }, 3);
    try testing.expect(f.driver.finished());
    try testing.expectEqual(@as(u32, 0), f.table.count());
    // No slot connects again, however long the driver ticks.
    f.driver.tick(1_000);
    try testing.expectEqual(@as(u32, 0), f.hand.pending_count);
    try testing.expect(f.driver.finished());
}

test "valkey driver: a stopped driver isn't finished while a result is still to be taken" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    try f.driver.submit(3, .{ .get = "k" }, 1);
    f.driver.tick(1);
    _ = f.answer("$1\r\nv\r\n", 2);
    // The result holds slot 0's buffer, so no receive is armed: the stop releases its
    // entry at once, but the driver isn't finished until the result is taken.
    f.driver.stop(3);
    try testing.expectEqual(@as(u32, 0), f.table.count());
    try testing.expect(!f.driver.finished());
    try testing.expectEqualStrings("v", (try f.driver.nextDone().?.result).value.?);
    try testing.expect(f.driver.finished());
}
