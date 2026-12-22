//! A scripted world for the login routes' tests and simulation: one Valkey host, one
//! Postgres and EVE's SSO, behind the calls the login makes. Not used by the server.
//!
//! `World` is an I/O type for the Valkey driver: it takes connects, sends, receives,
//! drops, cancels and releases, counted on a real connection table with the calls the
//! real I/O types make, and completes each after a delay drawn from a seeded stream. The
//! scripted Valkey reads each command from the bytes sent, keeps a small store and
//! answers it. A connect to `postgres_port` reaches a stand-in Postgres
//! (src/pg/stand_in.zig) whose users and characters every connection shares, so the
//! login's links run against it. `Pool` is the outgoing pool: it answers EVE's signing key request with the
//! test key (sso/jwt_vectors.zig) and a token exchange with a token that key signed, after
//! a drawn delay. Either side can be taken down: Valkey refuses connects and resets every
//! connection; SSO fails every request as a timeout would.
//!
//! For the server's own tests, `World` meets the whole I/O contract: `arrive` queues a
//! client whose request bytes the accept in flight takes, and whatever the server sends it
//! collects (`sentTo`).
//!
//! The token is the vectors' fixed one, so a login checks it at `jwt_vectors.now` with
//! `jwt_vectors.client_id`.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const connections = @import("connections.zig");
const pool_type = @import("../net/pool.zig");
const tls = @import("../net/tls.zig");
const keys = @import("../sso/keys.zig");
const vectors = @import("../sso/jwt_vectors.zig");
const stand_in = @import("../pg/stand_in.zig");

/// Where the world's Postgres listens, and what it takes to log in there.
pub const postgres_port: u16 = 5432;
pub const postgres_password = "madeUpPostgresPassword0123456789";
pub const postgres_options: stand_in.Options = .{ .user = "app", .database = "coalition", .password = postgres_password };

/// The character the vectors' token names.
pub const character_id: u64 = 2112625428;
pub const character_name = "Gewnthar Test";

const pending_max: u32 = 64;
const conns_max: u32 = 16;
const store_max: u32 = 64;
const text_max: u32 = 96;
const output_max: u32 = 2048;
const arrivals_max: u32 = 8;
const hello_accepted = "%2\r\n$6\r\nserver\r\n$6\r\nvalkey\r\n$5\r\nproto\r\n:3\r\n";

const Pending = struct {
    submission: io.Submission,
    due: u64,
};

const Conn = struct {
    peer: ?io.PeerId = null,
    /// A client the server accepted: what it sends is collected in `input`, not answered,
    /// and once its `output` is read it waits, or reads the end of its stream once closed.
    client: bool = false,
    closed: bool = false,
    /// Dropped or reset: its operations end with PeerDown.
    broken: bool = false,
    /// A cancel reached it: its operations end with Canceled, as on the real types.
    canceled: bool = false,
    /// A connection to the world's Postgres: what it sends goes to this stand-in.
    postgres: ?stand_in.StandIn = null,
    /// Bytes sent and not yet read as a command, and the answers not yet received.
    input: [output_max]u8 = undefined,
    input_len: u32 = 0,
    output: [output_max]u8 = undefined,
    output_len: u32 = 0,
};

const Entry = struct {
    key: [text_max]u8 = undefined,
    key_len: u8 = 0,
    value: [text_max]u8 = undefined,
    value_len: u8 = 0,
};

pub const World = struct {
    table: *connections.Table,
    prng: std.Random.DefaultPrng,
    tick: u64 = 0,
    /// Completions come 0 to this many ticks after their submission.
    delay_max: u32 = 0,
    valkey_down: bool = false,
    postgres_down: bool = false,
    /// Random bytes can't be drawn while set.
    random_down: bool = false,
    /// The stand-in Postgres's schema version and its users and characters.
    schema: u32 = 0,
    users: stand_in.Users = .{},
    /// The stand-in Postgres's groups, their members and requests (migration 8).
    groups: stand_in.Groups = .{},
    pending: [pending_max]Pending = undefined,
    pending_count: u32 = 0,
    conns: [conns_max]Conn = @splat(.{}),
    store: [store_max]Entry = @splat(.{}),
    sockets: io.Socket = 100,
    commands: u64 = 0,
    /// Clients waiting for an accept: their request bytes, and whether they close after.
    arrivals: [arrivals_max]struct { bytes: []const u8, closed: bool } = undefined,
    arrivals_count: u32 = 0,
    /// What the server sent the last client whose entry it released.
    closed_sent: [output_max]u8 = undefined,
    closed_sent_len: u32 = 0,

    pub fn init(table: *connections.Table, seed: u64) World {
        assert(table.count() == 0);
        assert(table.capacity() <= conns_max);
        return .{ .table = table, .prng = .init(seed) };
    }

    pub fn draw(self: *World, below: u32) u32 {
        assert(below > 0);
        const value = self.prng.random().uintLessThan(u32, below);
        assert(value < below);
        return value;
    }

    pub fn now(self: *World) io.Instant {
        assert(self.tick < std.math.maxInt(u64) / constants.tick_ns);
        const result = self.tick * constants.tick_ns;
        assert(result / constants.tick_ns == self.tick);
        return result;
    }

    /// Queues a client that sends `bytes` (which must outlive it), then waits for more, or
    /// with `closed`, ends its stream.
    pub fn arrive(self: *World, bytes: []const u8, closed: bool) void {
        assert(self.arrivals_count < arrivals_max);
        assert(bytes.len <= output_max);
        self.arrivals[self.arrivals_count] = .{ .bytes = bytes, .closed = closed };
        self.arrivals_count += 1;
    }

    /// What the server has sent the client on `peer` so far.
    pub fn sentTo(self: *World, peer: io.PeerId) []const u8 {
        const conn = self.connOf(peer);
        assert(conn.client);
        return conn.input[0..conn.input_len];
    }

    /// The peer of the client that arrived `nth` (from 0) among those still open.
    pub fn clientPeer(self: *const World, nth: u32) ?io.PeerId {
        var seen: u32 = 0;
        for (self.conns) |conn| {
            if (!conn.client or conn.peer == null) continue;
            if (seen == nth) return conn.peer;
            seen += 1;
        }
        return null;
    }

    pub fn randomBytes(self: *World, buffer: []u8) io.RandomError!void {
        assert(buffer.len > 0);
        assert(buffer.len <= constants.io_random_bytes_max);
        if (self.random_down) return error.RandomUnavailable;
        self.prng.random().bytes(buffer);
    }

    pub fn submit(self: *World, submission: io.Submission) io.SubmitError!void {
        assert(self.pending_count < pending_max);
        io.real.assertOperationBytes(submission.operation);
        if (io.operationPeer(submission.operation)) |peer| {
            self.table.assertRoomFor(peer, submission.operation);
            self.table.operationSubmitted(submission.operation);
        }
        const delay: u64 = if (self.delay_max == 0) 0 else self.draw(self.delay_max + 1);
        self.pending[self.pending_count] = .{ .submission = submission, .due = self.tick + delay };
        self.pending_count += 1;
    }

    pub fn drop(self: *World, peer: io.PeerId) io.DropError!void {
        assert(self.table.lookup(peer) != null);
        try self.table.dropAdmit(peer);
        self.connOf(peer).broken = true;
    }

    pub fn release(self: *World, peer: io.PeerId) io.ReleaseError!void {
        assert(self.table.lookup(peer) != null);
        const conn = self.connOf(peer);
        _ = try self.table.release(peer);
        if (conn.client) {
            @memcpy(self.closed_sent[0..conn.input_len], conn.input[0..conn.input_len]);
            self.closed_sent_len = conn.input_len;
        }
        conn.* = .{};
    }

    fn connOf(self: *World, peer: io.PeerId) *Conn {
        for (&self.conns) |*conn| {
            if (conn.peer == peer) return conn;
        }
        unreachable; // Every peer the driver names came from a connect here.
    }

    /// Valkey crashes: every connection to it resets and the store empties.
    pub fn crash(self: *World) void {
        assert(self.pending_count <= pending_max);
        for (&self.conns) |*conn| {
            if (conn.peer != null and !conn.client and conn.postgres == null) conn.broken = true;
        }
        self.store = @splat(.{});
        assert(self.storeCount() == 0);
    }

    /// Postgres restarts: every connection to it resets; its rows stay.
    pub fn restartPostgres(self: *World) void {
        assert(self.pending_count <= pending_max);
        for (&self.conns) |*conn| {
            if (conn.peer != null and conn.postgres != null) conn.broken = true;
        }
        for (self.conns) |conn| assert(conn.peer == null or conn.postgres == null or conn.broken);
    }

    pub fn storeCount(self: *const World) u32 {
        var count: u32 = 0;
        for (self.store) |entry| count += @intFromBool(entry.key_len > 0);
        assert(count <= store_max);
        return count;
    }

    /// The stored value of `key`, if any.
    pub fn valueOf(self: *const World, key: []const u8) ?[]const u8 {
        assert(key.len > 0 and key.len <= text_max);
        for (&self.store) |*entry| {
            if (entry.key_len > 0 and std.mem.eql(u8, entry.key[0..entry.key_len], key)) return entry.value[0..entry.value_len];
        }
        return null;
    }

    /// Stores `value` under `key` as a SET would: for a test to plant what Valkey holds.
    pub fn put(self: *World, key: []const u8, value: []const u8) void {
        assert(key.len > 0 and key.len <= text_max);
        assert(value.len <= text_max);
        const entry = self.find(key) orelse self.room();
        @memcpy(entry.key[0..key.len], key);
        entry.key_len = @intCast(key.len);
        @memcpy(entry.value[0..value.len], value);
        entry.value_len = @intCast(value.len);
    }

    /// Deletes `key` as a DEL would, or as its expiry would: for a test to end a session.
    pub fn remove(self: *World, key: []const u8) void {
        assert(key.len > 0 and key.len <= text_max);
        const entry = self.find(key) orelse return;
        entry.* = .{};
        assert(self.find(key) == null);
    }

    /// Completes up to `completions.len` operations due by now.
    pub fn poll(self: *World, completions: []io.Completion) u32 {
        assert(completions.len > 0);
        var count: u32 = 0;
        var at: u32 = 0;
        while (at < self.pending_count and count < completions.len) {
            const result = self.resultOf(&self.pending[at]) orelse {
                at += 1;
                continue;
            };
            const submission = self.pending[at].submission;
            self.pending[at] = self.pending[self.pending_count - 1];
            self.pending_count -= 1;
            if (io.operationPeer(submission.operation) != null) self.table.operationCompleted(submission.operation);
            completions[count] = .{ .id = submission.id, .result = result };
            count += 1;
        }
        assert(count <= completions.len);
        return count;
    }

    fn resultOf(self: *World, pending: *const Pending) ?io.Result {
        if (pending.due > self.tick) return null;
        switch (pending.submission.operation) {
            .connect => |connect| return .{ .connect = self.connected(connect.address) },
            .send => |send| {
                const conn = self.connOf(send.peer);
                if (conn.canceled) return .{ .send = error.Canceled };
                if (conn.broken) return .{ .send = error.PeerDown };
                if (conn.postgres != null) {
                    takePostgres(conn, send.bytes);
                    return .{ .send = @intCast(send.bytes.len) };
                }
                if (conn.client) {
                    assert(conn.input_len + send.bytes.len <= output_max);
                    @memcpy(conn.input[conn.input_len..][0..send.bytes.len], send.bytes);
                    conn.input_len += @intCast(send.bytes.len);
                    return .{ .send = @intCast(send.bytes.len) };
                }
                self.take(conn, send.bytes);
                return .{ .send = @intCast(send.bytes.len) };
            },
            .receive => |receive| {
                const conn = self.connOf(receive.peer);
                if (conn.canceled) return .{ .receive = error.Canceled };
                if (conn.broken) return .{ .receive = error.PeerDown };
                if (conn.output_len == 0) return if (conn.closed) .{ .receive = 0 } else null;
                const len = @min(conn.output_len, @as(u32, @intCast(receive.buffer.len)));
                @memcpy(receive.buffer[0..len], conn.output[0..len]);
                @memmove(conn.output[0 .. conn.output_len - len], conn.output[len..conn.output_len]);
                conn.output_len -= len;
                return .{ .receive = len };
            },
            .cancel => |cancel| {
                self.connOf(cancel.peer).canceled = true;
                return .{ .cancel = 0 };
            },
            .accept => return if (self.arrivals_count == 0) null else .{ .accept = self.accepted() },
            .execute => unreachable, // Nothing here runs statements.
        }
    }

    /// Takes the oldest arrival into the table, as the real types' accepts do.
    fn accepted(self: *World) io.AcceptError!io.PeerId {
        assert(self.arrivals_count > 0);
        const arrival = self.arrivals[0];
        var at: u32 = 1;
        while (at < self.arrivals_count) : (at += 1) self.arrivals[at - 1] = self.arrivals[at];
        self.arrivals_count -= 1;
        const conn = for (&self.conns) |*conn| {
            if (conn.peer == null) break conn;
        } else unreachable; // One per table entry.
        self.sockets += 1;
        const peer = try self.table.acquire(self.sockets);
        conn.* = .{ .peer = peer, .client = true, .closed = arrival.closed };
        @memcpy(conn.output[0..arrival.bytes.len], arrival.bytes);
        conn.output_len = @intCast(arrival.bytes.len);
        assert(self.table.lookup(peer) != null);
        return peer;
    }

    fn connected(self: *World, address: io.Address) io.ConnectError!io.PeerId {
        assert(self.table.count() <= self.table.capacity());
        const postgres = address.port == postgres_port;
        if (if (postgres) self.postgres_down else self.valkey_down) return error.Refused;
        const conn = for (&self.conns) |*conn| {
            if (conn.peer == null) break conn;
        } else unreachable; // One per table entry.
        self.sockets += 1;
        const peer = try self.table.acquireConnected(self.sockets);
        conn.* = .{ .peer = peer };
        if (postgres) {
            conn.postgres = .init(postgres_options, &self.schema);
            conn.postgres.?.users = &self.users;
            conn.postgres.?.groups = &self.groups;
        }
        return peer;
    }

    /// Takes bytes sent to Postgres, and answers every whole message in them.
    fn takePostgres(conn: *Conn, bytes: []const u8) void {
        assert(conn.postgres != null and !conn.client);
        assert(conn.input_len + bytes.len <= output_max);
        @memcpy(conn.input[conn.input_len..][0..bytes.len], bytes);
        conn.input_len += @intCast(bytes.len);
        var output: stand_in.Output = .{ .buffer = conn.output[conn.output_len..] };
        // The driver sends only what Postgres takes, and the answers fit the buffer.
        const taken = conn.postgres.?.feed(conn.input[0..conn.input_len], &output) catch unreachable;
        conn.output_len += output.length;
        @memmove(conn.input[0 .. conn.input_len - taken], conn.input[taken..conn.input_len]);
        conn.input_len -= taken;
    }

    /// Takes bytes sent, and answers every whole command in them.
    fn take(self: *World, conn: *Conn, bytes: []const u8) void {
        assert(conn.input_len + bytes.len <= output_max);
        @memcpy(conn.input[conn.input_len..][0..bytes.len], bytes);
        conn.input_len += @intCast(bytes.len);
        var arguments: [8][]const u8 = undefined;
        const parsed = parseCommand(conn.input[0..conn.input_len], &arguments) orelse return;
        var answer_buffer: [output_max]u8 = undefined;
        const text = self.answer(arguments[0..parsed.count], &answer_buffer);
        assert(conn.output_len + text.len <= output_max);
        @memcpy(conn.output[conn.output_len..][0..text.len], text);
        conn.output_len += @intCast(text.len);
        @memmove(conn.input[0 .. conn.input_len - parsed.consumed], conn.input[parsed.consumed..conn.input_len]);
        conn.input_len -= parsed.consumed;
        self.commands += 1;
    }

    fn answer(self: *World, arguments: []const []const u8, buffer: *[output_max]u8) []const u8 {
        assert(arguments.len > 0);
        const name = arguments[0];
        if (std.mem.eql(u8, name, "HELLO")) return hello_accepted;
        const key = arguments[1];
        if (std.mem.eql(u8, name, "SET")) {
            // SET key value XX KEEPTTL stores only over a key that is there.
            const existing = arguments.len == 5 and std.mem.eql(u8, arguments[3], "XX");
            // The only other SET the login sends sets an expiry; this one keeps the key's.
            assert(existing == !std.mem.eql(u8, arguments[3], "EX"));
            assert(!existing or std.mem.eql(u8, arguments[4], "KEEPTTL"));
            if (existing and self.find(key) == null) return "_\r\n";
            self.put(key, arguments[2]);
            return "+OK\r\n";
        }
        if (std.mem.eql(u8, name, "GET")) {
            const entry = self.find(key) orelse return "_\r\n";
            return std.fmt.bufPrint(buffer, "${d}\r\n{s}\r\n", .{ entry.value_len, entry.value[0..entry.value_len] }) catch unreachable;
        }
        assert(std.mem.eql(u8, name, "DEL"));
        const entry = self.find(key) orelse return ":0\r\n";
        entry.* = .{};
        return ":1\r\n";
    }

    /// A free entry, or with none, the oldest session's: sessions pile up, one per login,
    /// so a full store evicts one, as Valkey does at its memory limit. Logins waiting for
    /// their callback are never evicted.
    fn room(self: *World) *Entry {
        for (&self.store) |*entry| {
            if (entry.key_len == 0) return entry;
        }
        for (&self.store) |*entry| {
            if (std.mem.startsWith(u8, entry.key[0..entry.key_len], "session:")) return entry;
        }
        unreachable; // At most one login waits per client.
    }

    fn find(self: *World, key: []const u8) ?*Entry {
        assert(key.len > 0 and key.len <= text_max);
        for (&self.store) |*entry| {
            if (entry.key_len > 0 and std.mem.eql(u8, entry.key[0..entry.key_len], key)) return entry;
        }
        return null;
    }
};

const Parsed = struct { consumed: u32, count: u32 };

/// One whole RESP array of bulk strings, or null while it is still arriving.
fn parseCommand(input: []const u8, arguments: *[8][]const u8) ?Parsed {
    assert(input.len <= output_max);
    if (input.len < 4 or input[0] != '*') return null;
    var at: usize = 1;
    const count = readNumber(input, &at) orelse return null;
    assert(count > 0 and count <= arguments.len);
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        if (at >= input.len) return null;
        assert(input[at] == '$');
        at += 1;
        const len = readNumber(input, &at) orelse return null;
        if (at + len + 2 > input.len) return null;
        arguments[index] = input[at..][0..len];
        at += len + 2;
    }
    return .{ .consumed = @intCast(at), .count = @intCast(count) };
}

/// A decimal number ending in CRLF at `at`, which moves past it.
fn readNumber(input: []const u8, at: *usize) ?usize {
    const end = std.mem.findPos(u8, input, at.*, "\r\n") orelse return null;
    const value = std.fmt.parseUnsigned(usize, input[at.*..end], 10) catch unreachable;
    at.* = end + 2;
    assert(at.* <= input.len);
    return value;
}

/// The token reply's body: the vectors' signed token.
pub const token_body = "{\"access_token\":\"" ++ vectors.valid ++
    "\",\"expires_in\":1199,\"token_type\":\"Bearer\",\"refresh_token\":\"abc\"}";
const key_body = "{\"keys\":[{\"kty\":\"RSA\",\"kid\":\"" ++ vectors.key_id ++
    "\",\"e\":\"AQAB\",\"n\":\"" ++ vectors.modulus ++ "\"}]}";

/// What the scripted SSO answers a token exchange with.
pub const ExchangeReply = enum { token, refused, garbled, no_refresh, refresh_twice, refresh_empty };

const Slot = struct {
    busy: bool = false,
    due: u64 = 0,
    request: tls.Request = undefined,
};

pub const Pool = struct {
    world: *World,
    sso_down: bool = false,
    /// Nothing completes while set: a step that never ends.
    stalled: bool = false,
    exchange_reply: ExchangeReply = .token,
    slots: [pool_type.requests_max]Slot = @splat(.{}),
    exchanges: u64 = 0,
    /// The last exchange's request, for the tests to read.
    last_request: [constants.sso_exchange_request_size_max]u8 = undefined,
    last_request_len: u32 = 0,

    pub fn submit(self: *Pool, request: tls.Request) pool_type.SubmitError!u32 {
        assert(request.bytes.len > 0);
        assert(request.response.len > 0);
        const slot = for (&self.slots, 0..) |*slot, index| {
            if (!slot.busy) break index;
        } else return error.PoolFull;
        const delay: u64 = if (self.world.delay_max == 0) 0 else self.world.draw(self.world.delay_max + 1);
        self.slots[slot] = .{ .busy = true, .due = self.world.tick + delay, .request = request };
        if (!std.mem.eql(u8, request.bytes, keys.request)) {
            self.exchanges += 1;
            @memcpy(self.last_request[0..request.bytes.len], request.bytes);
            self.last_request_len = @intCast(request.bytes.len);
        }
        return @intCast(slot);
    }

    pub fn poll(self: *Pool) ?pool_type.Completion {
        assert(self.slots.len == pool_type.requests_max);
        if (self.stalled) return null;
        for (&self.slots, 0..) |*slot, index| {
            if (!slot.busy or slot.due > self.world.tick) continue;
            slot.busy = false;
            return .{ .slot = @intCast(index), .result = self.answer(slot.request) };
        }
        return null;
    }

    fn answer(self: *Pool, request: tls.Request) tls.FetchError!u32 {
        assert(request.bytes.len > 0);
        if (self.sso_down) return error.Timeout;
        if (std.mem.eql(u8, request.bytes, keys.request)) return written(request.response, 200, key_body);
        return switch (self.exchange_reply) {
            .token => written(request.response, 200, token_body),
            .refused => written(request.response, 400, "{\"error\":\"invalid_grant\"}"),
            .garbled => written(request.response, 200, "{\"access_token\":7}"),
            .no_refresh => written(request.response, 200, "{\"access_token\":\"" ++ vectors.valid ++ "\"}"),
            .refresh_twice => written(request.response, 200, token_body[0 .. token_body.len - 1] ++ ",\"refresh_token\":\"x\"}"),
            .refresh_empty => written(request.response, 200, "{\"refresh_token\":\"\",\"access_token\":\"" ++ vectors.valid ++ "\"}"),
        };
    }
};

fn written(response: []u8, status: u16, body: []const u8) u32 {
    assert(body.len < response.len);
    const text = std.fmt.bufPrint(response, "HTTP/1.1 {d} X\r\nContent-Length: {d}\r\n\r\n{s}", .{ status, body.len, body }) catch unreachable;
    assert(text.len <= response.len);
    return @intCast(text.len);
}
