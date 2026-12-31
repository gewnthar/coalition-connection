//! Server loop (roadmap core 3 and core 6).
//!
//! Job:
//!   Join the pieces 0.1 needs into one loop, so a request gets a page back: keep one
//!   accept in flight on the listener, receive each connection's request into its own
//!   buffer, parse the head as it arrives, route a whole request, write the response into a
//!   buffer from the shared pool and send it, then keep the connection for its next request
//!   or close it. Every connection moves only through the connection state machine
//!   (`connection_state.zig`): the loop turns each completion, parse result and deadline
//!   into an `Event`, carries out the `Action` the transition returns, sets the `Deadline`
//!   it names, and changes the entry's state only through `Table.setState`.
//!
//! Generic over the I/O type (`comptime IO: type`, checked against the I/O contract), so the
//! simulator drives exactly this code, faults and all, and the server drives it with the
//! real io_uring type.
//!
//! Inputs:
//!   Completions from the I/O type; the clock it reads; one listening socket.
//!
//! Outputs:
//!   Submissions to the I/O type: accepts, receives, sends, cancels; drops and releases.
//!
//! Limits (src/constants.zig):
//!   A connection table of up to `connection_table_size_max` entries, each with one request
//!   buffer of `http_request_size_max` bytes; a pool of `http_response_buffers_max`
//!   response buffers of `http_response_size_max` bytes; `server_connection_state_size_max`
//!   bytes of loop state per connection; `http_requests_per_connection_max` requests per
//!   connection; the idle, read and write timeouts. Everything is allocated in `init`,
//!   during startup, and nothing after.
//!
//! One tick, bounded: poll completions in batches of `server_completions_batch`, at most
//! `polls_per_tick_max` polls, handling each as it comes; read the clock; then one pass over
//! the table (resubmit what was refused on an earlier tick, hand the machine the drops that
//! ran out while a receive or send is still in flight, the deadlines that passed and the
//! closing connections with nothing left in flight); then submit the accept if none is in flight and no wait after Backpressure
//! runs. A refused submission waits for the next tick, never retried in the same one.
//!
//! A connection that finds the response pool empty, or others already waiting, queues in
//! `writing` for a buffer: buffers go to waiters in the order they asked, before the pass
//! over the table, and a waiter whose write deadline passes leaves the queue and is dropped.
//!
//! Requests: a head arrives byte by byte as often as whole; the parser resumes where it
//! left off (the entry's `HeadScan`). A head the parser refuses gets that error's status
//! and the connection closes. A whole request is routed (`router.zig`) and answered. The
//! connection closes after the response when the request asks for it (HTTP/1.0, or
//! "Connection: close"), when bytes followed the request's end (no pipelining), or when it
//! was the connection's last allowed request. Each request's client is named when its head
//! parses (`client_ip.zig`): the address in its X-Real-IP, or, with no single address
//! there, the peer, nginx itself; those fallbacks are counted by reason and logged, paced.
//! Routing reads the request again from the connection's buffer, which holds it untouched
//! until the response has gone, so nothing of a request outlives the transition that saw
//! it whole.
//!
//! Stopping: `stop` stops accepting (`stopAccepting`: no new accept is submitted, and the
//! one in flight still completes), and hands every idle connection (one waiting for a request, kept alive or new)
//! a deadline that has already passed, so the next pass closes it through the machine as
//! an idle timeout would. A connection part way through a request is answered, and its
//! response closes it. Every connection therefore ends within `Settings.stopNs`, and
//! `finished` says when none is left. The accept already in flight can't be cancelled (the
//! contract cancels only a connection's operations), so the caller ends it by connecting to
//! the listener once itself; the server program does (src/main.zig).
//!
//! Login: `LoginServer` adds the login routes (`login.zig`). A whole request whose path is
//! one of theirs starts a wait there instead of being routed; the connection stays in
//! `writing`, holding no buffer, until the wait is answered, then writes the answer like
//! any reply. The loop hands the Valkey driver its completions (their ids say so), ticks
//! the login after its polls, and drops a connection's wait when the connection closes.
//! Its deadline meanwhile is the login's timeout and a write deadline, which the login's
//! own answer at its timeout always beats. Stopping waits for the waits to end, then stops
//! the driver, and `finished` waits for the login to finish too. `Server` has no login.
//!
//! Storage: a login server may also hold the Postgres driver (src/pg/driver.zig), handed
//! over with `attachStorage` once startup has checked the schema through it. The loop
//! hands it its completions (their ids say so) and ticks it after its polls; a stop stops
//! it beside the Valkey driver, once no wait is left, and `finished` waits for it to
//! finish. The login submits its own jobs, and each that ends goes back to it; what
//! else submits jobs while serving (the token sweep, `attachStorageJobs`) is called before
//! each of the driver's ticks and handed every other job it ended.
//!
//! Not yet: a 413 is sent and closed at once rather than after a moment's drain.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const connections = @import("connections.zig");
const machine = @import("connection_state.zig");
const http_request = @import("http_request.zig");
const http_response = @import("http_response.zig");
const router = @import("router.zig");
const client_ip = @import("client_ip.zig");
const login_type = @import("login.zig");
const pg_driver = @import("../pg/driver.zig");
const valkey_driver = @import("../valkey/driver.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;

const Table = connections.Table;
const request_size = constants.http_request_size_max;
const response_size = constants.http_response_size_max;
const batch = constants.server_completions_batch;

/// The index an accept's operation id carries: past every entry of the largest table.
const accept_index: u32 = std.math.maxInt(u16);
/// An operation id is a serial above the 16 bits of its entry's index.
const index_mask: io.OperationId = std.math.maxInt(u16);
/// The largest serial that still fits above the index.
const serial_max: u64 = std.math.maxInt(u48);

/// Polls in one tick. Reason: enough to take every operation the ring can hold, in
/// batches, with one poll to spare. Operations submitted during the polls may finish in
/// time for a later poll of the same tick, so the bound, not an empty poll, is what
/// keeps a busy tick from running on.
pub const polls_per_tick_max: u32 = constants.io_operations_in_flight_max / batch + 1;

comptime {
    assert(constants.connection_table_size_max <= accept_index);
    // The Valkey and Postgres drivers' operation ids never name each other's slots, nor
    // the accept.
    assert(valkey_driver.id_index_first + valkey_driver.slots_max <= pg_driver.id_index_first);
    assert(pg_driver.id_index_first + pg_driver.slots_max <= accept_index);
    assert(constants.http_response_buffers_max <= std.math.maxInt(u16));
    assert(batch <= constants.io_operations_in_flight_max);
    assert(@sizeOf(?Conn) <= constants.server_connection_state_size_max);
}

/// How long each of a connection's deadlines runs, in nanoseconds on the I/O type's clock,
/// and how many requests one connection serves. The server takes the defaults; a
/// simulation scales the deadlines to its ticks and lowers the request limit to reach it.
pub const Settings = struct {
    idle_ns: u64 = constants.http_idle_timeout_ns,
    read_ns: u64 = constants.http_read_timeout_ns,
    write_ns: u64 = constants.http_write_timeout_ns,
    requests_max: u32 = constants.http_requests_per_connection_max,
    /// How long a login route may wait for its answer: the login's timeout with a login
    /// server, 0 without one.
    login_ns: u64 = 0,

    /// How long a stop may take once `stopAccepting` ran: a connection part way through a
    /// request reads within the read deadline, may wait for a login's answer, writes within
    /// the write deadline, and once closing is dropped again on each write deadline until
    /// the drops run out and a cancel goes; one more write deadline covers the cancel and
    /// the drain. Idle connections are closed at once.
    pub fn stopNs(settings: Settings) u64 {
        assert(settings.read_ns > 0 and settings.write_ns > 0);
        // Far below the top of a u64, so the sum can't wrap.
        assert(settings.longest() < std.math.maxInt(u64) / @as(u64, constants.io_drop_attempts_max + 4));
        assert(settings.idle_ns > 0);
        return settings.read_ns + settings.login_ns + settings.write_ns * (constants.io_drop_attempts_max + 2);
    }

    /// The longest of the four deadlines, for the bound on a clock reading.
    fn longest(settings: Settings) u64 {
        assert(settings.read_ns > 0 and settings.write_ns > 0 and settings.idle_ns > 0);
        const result = @max(@max(settings.idle_ns, settings.login_ns), @max(settings.read_ns, settings.write_ns));
        assert(result >= settings.idle_ns and result >= settings.read_ns and result >= settings.write_ns);
        return result;
    }
};

pub const InitError = error{OutOfMemory};

/// What the loop has done. For metrics and tests; two simulated runs with the same seed
/// must match field for field.
pub const Counts = struct {
    accepts: u64 = 0,
    /// Accepts that handed back no connection: the table was full, the peer went, or the
    /// system was short; the last of these counted apart too, since the loop then waits.
    accept_failures: u64 = 0,
    accept_backpressure: u64 = 0,
    /// Accepts the I/O type refused because someone other than the proxy connected; each is
    /// counted in `accept_failures` too.
    accept_refused_peers: u64 = 0,
    /// Accepts the I/O type refused with AcceptTooSoon: never, while the loop waits out
    /// every Backpressure itself.
    accept_too_soon: u64 = 0,
    receives: u64 = 0,
    bytes_received: u64 = 0,
    /// Whole requests read, and heads the parser refused.
    requests: u64 = 0,
    refusals: u64 = 0,
    /// Heads parsed whose X-Real-IP gave the client's address, and those answered as the
    /// peer's own instead, by reason (`client_ip.Fallback`).
    client_addresses: u64 = 0,
    client_missing: u64 = 0,
    client_empty: u64 = 0,
    client_list: u64 = 0,
    client_invalid: u64 = 0,
    sends: u64 = 0,
    bytes_sent: u64 = 0,
    /// Responses whose last byte went out.
    responses: u64 = 0,
    /// Submissions refused for now, and completions that said Backpressure: each tried
    /// again on a later tick.
    retries: u64 = 0,
    /// Replies that queued for a response buffer, and waiting connections whose deadline
    /// dropped them before one came.
    buffer_waits: u64 = 0,
    waits_dropped: u64 = 0,
    /// Deadlines met while reading (idle or read), while writing, and while closing.
    deadlines_reading: u64 = 0,
    deadlines_writing: u64 = 0,
    deadlines_closing: u64 = 0,
    drops: u64 = 0,
    exhausted: u64 = 0,
    /// Drops that ran out whose receive or send came back before the cancel went: nothing
    /// was left to cancel, so none was submitted.
    exhausted_settled: u64 = 0,
    /// Cancels refused for room whose receive or send came back before they went again:
    /// given up, as nothing was left to cancel.
    cancels_given_up: u64 = 0,
    cancels: u64 = 0,
    releases: u64 = 0,
    /// Requests that waited for a login route's answer.
    login_waits: u64 = 0,
    trace: u64 = fnv_offset,
};

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

/// The response a connection writes once it holds a buffer: the routed page for its
/// request, closing after it or not, or a refusal's status, always closing.
const Reply = union(enum) {
    respond: machine.After,
    refusal: http_response.Status,
    /// A login route's answer, which the login holds until it is written.
    login: machine.After,
};

/// A connection's client before its request's head parses: the value a request with no
/// X-Real-IP gets too. An optional would tell the two apart, but takes the loop's state
/// past `server_connection_state_size_max`; `head_len` tells them apart instead.
const client_none: client_ip.Client = .{ .peer = .missing };

/// The loop's own state for one connection, beside its table entry.
const Conn = struct {
    peer: io.PeerId,
    /// When the state's deadline passes, or null with none.
    deadline: ?io.Instant = null,
    /// The receive or send in flight, and the cancel in flight, by id.
    operation: ?io.OperationId = null,
    cancel: ?io.OperationId = null,
    /// A submission refused, or a completion that said Backpressure, to submit on a later
    /// tick than `retry_tick`.
    retry: ?io.Kind = null,
    retry_tick: u64 = 0,
    /// The reply waiting in the queue for a response buffer; `response` is null meanwhile.
    waiting: ?Reply = null,
    /// Bytes in the request buffer; the head's length once it parsed (0 before), and the
    /// whole request's.
    filled: u32 = 0,
    head_len: u32 = 0,
    request_len: u32 = 0,
    /// Requests read on this connection.
    requests: u32 = 0,
    /// The client of the request being answered, named once its head parsed; until then,
    /// and between requests, `client_none`.
    client: client_ip.Client = client_none,
    /// The response buffer held, the response's length in it, and how much has gone.
    response: ?u16 = null,
    response_len: u32 = 0,
    sent: u32 = 0,
    /// Whether the connection closes once the response has gone.
    after: machine.After = .keep_open,
    /// A drop returned DropsExhausted: the next pass hands the machine `drop_exhausted`,
    /// outside the transition that dropped, so no transition runs inside another, unless
    /// the receive or send came back first and left nothing to cancel.
    exhausted: bool = false,
    /// The request waits for a login route's answer; `after` says whether the connection
    /// closes after it.
    login: bool = false,
};

/// The server without the login routes.
pub fn Server(comptime IO: type) type {
    return ServerOf(IO, void);
}

/// The server with the login routes, over the outgoing pool `Pool`.
pub fn LoginServer(comptime IO: type, comptime Pool: type) type {
    return ServerOf(IO, login_type.Login(IO, Pool));
}

fn ServerOf(comptime IO: type, comptime Routes: type) type {
    comptime io.assertContract(IO);
    const routing = Routes != void;
    return struct {
        const Self = @This();
        pub const Login = Routes;
        /// The Postgres driver a login server ticks once `attachStorage` ran.
        pub const Storage = if (routing) pg_driver.Driver(IO) else void;

        io: *IO,
        table: *Table,
        listener: io.Socket,
        settings: Settings,
        /// One per table entry, by index; null while the entry is free.
        conns: []?Conn,
        /// One request buffer per table entry, by index.
        request_buffers: []u8,
        /// The response pool, and its free buffers, a stack: `free[0..free_count]`.
        response_buffers: []u8,
        free: []u16,
        free_count: u32,
        /// Connections waiting for a response buffer, by index, in the order they asked: a
        /// ring of one slot per entry, `waiters[waiters_head..][0..waiters_count]`, wrapping.
        waiters: []u16,
        waiters_head: u32,
        waiters_count: u32,
        /// The latest clock reading, taken at the start of a tick and again after its polls.
        now: io.Instant,
        ticks: u64,
        serial: u64,
        /// The accept in flight, by id; whether to keep one in flight; and when an accept
        /// may go again after one came back with Backpressure.
        accept: ?io.OperationId,
        accepting: bool,
        /// `stop` ran: idle connections close, and every response closes.
        stopping: bool,
        accept_resume_at: ?io.Instant,
        /// An accept came back with Backpressure during this tick's polls.
        accept_backpressure: bool,
        /// Paces the log lines about requests answered as the peer's own.
        fallback_log: client_ip.FallbackLog,
        /// The login routes, once `attachLogin` ran; void for a server without them.
        login: if (routing) ?*Routes else void,
        /// The Postgres driver, once `attachStorage` ran; void for a server without logins.
        storage: if (routing) ?*Storage else void,
        /// What submits the driver's jobs while serving, once `attachStorageJobs` ran.
        storage_jobs: if (routing) ?pg_driver.Jobs(IO) else void,
        counts: Counts,

        /// Sizes everything from the table and `buffers_count` response buffers, during
        /// startup. The I/O type and the table are the caller's and must outlive this; the
        /// I/O type must already hold the table (`Real.init`, `Sim.attachTable`).
        pub fn init(
            startup: *StartupAllocator,
            io_type: *IO,
            table: *Table,
            listener: io.Socket,
            buffers_count: u32,
            settings: Settings,
        ) InitError!Self {
            assert(startup.allocationAllowed());
            assert(table.capacity() > 0 and table.capacity() <= constants.connection_table_size_max);
            assert(buffers_count > 0 and buffers_count <= constants.http_response_buffers_max);
            assert(listener >= 0 and table.count() == 0);
            assert(settings.longest() < std.math.maxInt(io.Instant) / 2);
            assert(settings.requests_max > 0 and settings.requests_max <= constants.http_requests_per_connection_max);
            const gpa = startup.allocator();
            const capacity = table.capacity();
            const conns = try gpa.alloc(?Conn, capacity);
            errdefer gpa.free(conns);
            const request_buffers = try gpa.alloc(u8, @as(u64, capacity) * request_size);
            errdefer gpa.free(request_buffers);
            const response_buffers = try gpa.alloc(u8, @as(u64, buffers_count) * response_size);
            errdefer gpa.free(response_buffers);
            const free = try gpa.alloc(u16, buffers_count);
            errdefer gpa.free(free);
            const waiters = try gpa.alloc(u16, capacity);
            @memset(conns, null);
            for (free, 0..) |*slot, index| slot.* = @intCast(buffers_count - 1 - index);
            const result: Self = .{
                .io = io_type,
                .table = table,
                .listener = listener,
                .settings = settings,
                .conns = conns,
                .request_buffers = request_buffers,
                .response_buffers = response_buffers,
                .free = free,
                .free_count = buffers_count,
                .waiters = waiters,
                .waiters_head = 0,
                .waiters_count = 0,
                .now = io_type.now(),
                .ticks = 0,
                .serial = 0,
                .accept = null,
                .accepting = true,
                .stopping = false,
                .accept_resume_at = null,
                .accept_backpressure = false,
                .fallback_log = .{},
                .login = if (routing) null else {},
                .storage = if (routing) null else {},
                .storage_jobs = if (routing) null else {},
                .counts = .{},
            };
            assert(result.free[result.free_count - 1] == 0); // The first taken is buffer 0.
            return result;
        }

        /// Hands the server its login routes, during startup, before the first tick. The
        /// login must be sized for this server's table, and its timeout fit `login_ns`.
        pub fn attachLogin(self: *Self, login: *Routes) void {
            comptime assert(routing);
            assert(self.login == null and self.ticks == 0);
            assert(login.waits.len == self.conns.len);
            assert(self.settings.login_ns >= login.settings.timeout_ns);
            self.login = login;
        }

        /// Hands the server the Postgres driver, during startup, before the first tick. Its
        /// slots may already be logged in: startup checks the schema through it first.
        pub fn attachStorage(self: *Self, storage: *Storage) void {
            comptime assert(routing);
            assert(self.storage == null and self.ticks == 0);
            assert(!storage.stopping and storage.io == self.io);
            self.storage = storage;
        }

        /// Hands the server what submits the Postgres driver's jobs while serving (the
        /// token sweep), during startup, after `attachStorage` and before the first tick.
        pub fn attachStorageJobs(self: *Self, jobs: pg_driver.Jobs(IO)) void {
            comptime assert(routing);
            assert(self.storage != null and self.storage_jobs == null);
            assert(self.ticks == 0);
            self.storage_jobs = jobs;
        }

        /// Frees what `init` took, during shutdown, once no connection is left and nothing
        /// is in flight.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            assert(self.table.accepted == 0);
            assert(self.accept == null);
            assert(self.free_count == self.free.len); // Every buffer is back.
            assert(self.waiters_count == 0);
            gpa.free(self.waiters);
            gpa.free(self.free);
            gpa.free(self.response_buffers);
            gpa.free(self.request_buffers);
            gpa.free(self.conns);
            self.* = undefined;
        }

        /// Stops keeping an accept in flight. The one in flight, if any, still completes and
        /// its connection is served; nothing new is accepted after it.
        pub fn stopAccepting(self: *Self) void {
            assert(self.accepting);
            // The accept in flight, if any, is still the loop's to take back.
            assert(self.accept == null or (self.accept.? & index_mask) == accept_index);
            self.accepting = false;
        }

        /// Stops the server in order: stops accepting, gives every idle connection a
        /// deadline that has passed, so the next pass closes it, and from now on closes
        /// each connection once its response has gone, so every connection ends within
        /// `Settings.stopNs`.
        pub fn stop(self: *Self) void {
            assert(!self.stopping);
            self.stopAccepting();
            self.stopping = true;
            var index: u32 = 0;
            while (index < self.conns.len) : (index += 1) {
                const conn = if (self.conns[index]) |*conn| conn else continue;
                // Idle: no byte of a request yet, so nothing is cut short.
                if (self.table.get(conn.peer).state == .idle) conn.deadline = self.now;
            }
            // The accept in flight, if any, is the only operation the stop leaves to finish
            // on its own; the caller ends it.
            assert(self.accept == null or (self.accept.? & index_mask) == accept_index);
        }

        /// Whether nothing is left: no connection, no accept in flight, and with the login
        /// routes, the login finished (its driver stopped and every exchange back).
        pub fn finished(self: *const Self) bool {
            assert(self.free_count <= self.free.len);
            const served = self.table.accepted == 0 and self.accept == null;
            assert(!served or self.free_count == self.free.len);
            if (!routing) return served;
            const stored = if (self.storage) |storage| storage.finished() else true;
            return served and self.login.?.finished() and stored;
        }

        /// One tick of the loop (see the file comment). Returns the completions it handled,
        /// so a caller that found none can wait before the next tick.
        pub fn tick(self: *Self) u32 {
            const ticks_before = self.ticks;
            assert(self.serial <= serial_max);
            self.ticks += 1;
            self.now = self.io.now();
            assert(!routing or self.login != null); // `attachLogin` ran.
            var completions: [batch]io.Completion = undefined;
            var handled: u32 = 0;
            var polls: u32 = 0;
            while (polls < polls_per_tick_max) : (polls += 1) {
                const count = self.io.poll(&completions);
                assert(count <= batch);
                for (completions[0..count]) |completion| self.onCompletion(completion);
                handled += count;
                if (count < batch) break;
            }
            assert(polls <= polls_per_tick_max);
            // Read after the polls, so the wait after a Backpressure they handed back is
            // never early (src/io/root.zig, Accepts).
            self.now = self.io.now();
            if (self.accept_backpressure) {
                self.accept_backpressure = false;
                self.accept_resume_at = self.now + constants.io_accept_backpressure_wait_ns;
            }
            if (routing) self.tickLogin();
            if (routing) self.tickStorage();
            // Buffers given back during the polls go to the connections that asked first.
            self.serveWaiters();
            self.sweep();
            // And the ones the pass gave back, so no buffer stays free while one waits.
            self.serveWaiters();
            assert(self.free_count == 0 or self.waiters_count == 0);
            self.keepAccepting();
            assert(self.ticks == ticks_before + 1);
            return handled;
        }

        fn trace(self: *Self, value: u64) void {
            // Called while a tick handles what an operation it submitted brought back.
            assert(self.ticks > 0);
            assert(self.serial > 0);
            self.counts.trace = (self.counts.trace ^ value) *% fnv_prime;
        }

        /// A fresh id for an operation of entry `index` (or `accept_index`): a serial no id
        /// in flight holds, above the index, so a completion names its connection.
        fn nextId(self: *Self, index: u32) io.OperationId {
            assert(index < self.conns.len or index == accept_index);
            assert(self.serial < serial_max); // About 2^48 operations: centuries of traffic.
            self.serial += 1;
            const id: io.OperationId = (self.serial << 16) | index;
            assert((id & index_mask) == index);
            return id;
        }

        fn connAt(self: *Self, index: u32) *Conn {
            assert(index < self.conns.len);
            assert(self.conns[index] != null); // A completion or a pass names a live entry.
            const conn = &self.conns[index].?;
            assert(@as(connections.IdParts, @bitCast(conn.peer)).index == index);
            return conn;
        }

        fn requestBuffer(self: *Self, index: u32) []u8 {
            assert(index < self.conns.len);
            assert(self.request_buffers.len == self.conns.len * request_size);
            return self.request_buffers[index * request_size ..][0..request_size];
        }

        fn responseBuffer(self: *Self, buffer: u16) []u8 {
            assert(buffer < self.free.len);
            assert(self.response_buffers.len == self.free.len * response_size);
            return self.response_buffers[@as(usize, buffer) * response_size ..][0..response_size];
        }

        /// Hands a completion to the accept or to its connection, after checking it is the
        /// operation in flight there: anything else is a broken I/O type.
        fn onCompletion(self: *Self, completion: io.Completion) void {
            if (routing) {
                if (Routes.Driver.owns(completion.id)) return self.login.?.driver.onCompletion(completion, self.now);
                if (Storage.owns(completion.id)) return self.storage.?.onCompletion(completion, self.now);
            }
            assert((completion.id >> 16) > 0 and (completion.id >> 16) <= self.serial);
            self.trace(completion.id);
            const index: u32 = @intCast(completion.id & index_mask);
            if (index == accept_index) {
                assert(completion.result == .accept);
                assert(self.accept == completion.id);
                self.accept = null;
                return self.onAccepted(completion.result.accept);
            }
            const conn = self.connAt(index);
            switch (completion.result) {
                .cancel => {
                    assert(conn.cancel == completion.id);
                    conn.cancel = null;
                },
                .receive => |result| {
                    assert(conn.operation == completion.id);
                    conn.operation = null;
                    self.onReceived(index, result);
                },
                .send => |result| {
                    assert(conn.operation == completion.id);
                    conn.operation = null;
                    self.onSent(index, result);
                },
                // The server submits no connect, and ids of the others carry no entry's index.
                .accept, .execute, .connect => unreachable,
            }
        }

        fn onAccepted(self: *Self, result: io.AcceptError!io.PeerId) void {
            assert(self.accept == null);
            const peer = result catch |err| {
                self.counts.accept_failures += 1;
                switch (err) {
                    // The I/O type refuses accepts for a while; `tick` sets when they resume.
                    error.Backpressure => {
                        self.accept_backpressure = true;
                        self.counts.accept_backpressure += 1;
                    },
                    // Closed already by the I/O type, or gone: accept the next one.
                    error.TableFull, error.PeerDown => {},
                    // Not nginx: closed by the I/O type, logged there, and never served.
                    error.PeerRefused => self.counts.accept_refused_peers += 1,
                }
                return;
            };
            const index: u32 = @as(connections.IdParts, @bitCast(peer)).index;
            assert(self.conns[index] == null); // Handed out twice.
            const entry = self.table.get(peer);
            // A new connection starts empty, on a reused entry too.
            assert(entry.state == .idle and !entry.busy() and !entry.canceled);
            assert(entry.scan.resume_at == 0);
            self.conns[index] = .{ .peer = peer };
            self.counts.accepts += 1;
            // Acquire set idle already; the transition gives the action and the deadline.
            const transition = machine.transition(.free, .accepted);
            assert(transition.to == .idle);
            self.setDeadline(&self.conns[index].?, transition.deadline);
            // Accepted after the stop (the accept already in flight, or the caller's own
            // connection that ends it): its request may be on the way, so it gets the read
            // deadline rather than the idle one, which keeps it inside `stopNs`.
            if (self.stopping) self.conns[index].?.deadline = self.now + self.settings.read_ns;
            self.act(index, transition.action);
        }

        /// Moves `index`'s connection by `event`: the entry's new state through the table,
        /// the deadline, then the action.
        fn apply(self: *Self, index: u32, event: machine.Event) void {
            assert(event != .accepted); // `onAccepted` takes an arrival.
            const conn = self.connAt(index);
            const peer = conn.peer;
            const from = self.table.get(peer).state;
            const transition = machine.transition(from, event);
            self.trace((@as(u64, @backingInt(from)) << 8) | @backingInt(transition.to));
            // Only release frees an entry.
            if (transition.to != from and transition.to != .free) self.table.setState(peer, transition.to);
            self.setDeadline(conn, transition.deadline);
            self.act(index, transition.action);
            assert((transition.to == .free) == (self.conns[index] == null));
            assert(transition.to == .free or self.table.get(peer).state == transition.to);
        }

        fn setDeadline(self: *Self, conn: *Conn, deadline: machine.Deadline) void {
            // A clock reading has centuries of room below the top of a u64.
            assert(self.now <= std.math.maxInt(io.Instant) - self.settings.longest());
            conn.deadline = switch (deadline) {
                .keep => conn.deadline,
                .clear => null,
                .idle => self.now + self.settings.idle_ns,
                .read => self.now + self.settings.read_ns,
                .write => self.now + self.settings.write_ns,
            };
            assert((deadline == .clear) == (conn.deadline == null) or deadline == .keep);
        }

        fn act(self: *Self, index: u32, action: machine.Action) void {
            const conn = self.connAt(index);
            assert(self.table.lookup(conn.peer) != null);
            // Nothing new goes to a connection waiting for a buffer but a drop.
            assert(conn.waiting == null or action == .drop);
            switch (action) {
                .none => {},
                // `conn.retry` already names it: it goes on the next tick.
                .resubmit => assert(conn.retry != null),
                .receive => self.submitReceive(index),
                .respond => |after| self.respond(index, after),
                .send_refusal => |status| self.startReply(index, .{ .refusal = status }),
                .send_rest => self.submitSend(index),
                .next_request => {
                    self.returnBuffer(conn);
                    // The parser left the scan empty when the head parsed.
                    assert(self.table.get(conn.peer).scan.resume_at == 0);
                    conn.filled = 0;
                    conn.head_len = 0;
                    conn.request_len = 0;
                    conn.after = .keep_open;
                    conn.client = client_none;
                    self.submitReceive(index);
                },
                .return_buffer => self.returnBuffer(conn),
                .drop => self.dropConn(index),
                .cancel => self.submitCancel(index),
                .release => self.release(index),
            }
        }

        /// Answers the whole request in the connection's buffer: routed at once, or, when its
        /// path is a login route's, once the login answers it.
        fn respond(self: *Self, index: u32, after: machine.After) void {
            if (routing) self.respondRouted(index, after) else self.startReply(index, .{ .respond = after });
        }

        fn respondRouted(self: *Self, index: u32, after: machine.After) void {
            comptime assert(routing);
            const conn = self.connAt(index);
            assert(conn.head_len > 0 and !conn.login);
            var scan: http_request.HeadScan = .{};
            // It parsed when it arrived, and its bytes haven't changed since.
            const request = http_request.parse(self.requestBuffer(index)[0..conn.head_len], &scan) catch |err| {
                std.debug.panic("server: a parsed head failed to parse again: {t}", .{err});
            };
            const login = self.login.?;
            const route = login.match(request.target) orelse return self.startReply(index, .{ .respond = after });
            self.counts.login_waits += 1;
            const body = self.requestBuffer(index)[conn.head_len..conn.request_len];
            if (login.begin(index, route, &request, body, self.now)) return self.startReply(index, .{ .login = after });
            conn.login = true;
            conn.after = after;
            conn.deadline = self.now + self.settings.login_ns + self.settings.write_ns;
            assert(self.table.get(conn.peer).state == .writing);
        }

        /// Ticks the login, then starts the reply of each wait it answered. Once the server
        /// stops and no wait is left, stops the login's driver.
        fn tickLogin(self: *Self) void {
            comptime assert(routing);
            const login = self.login.?;
            login.tick(self.now);
            var taken: u32 = 0;
            while (login.nextAnswered()) |index| : (taken += 1) {
                assert(taken < self.conns.len);
                const conn = self.connAt(index);
                assert(conn.login); // A connection that closed abandoned its wait.
                conn.login = false;
                const after = conn.after;
                conn.deadline = self.now + self.settings.write_ns;
                self.startReply(index, .{ .login = after });
            }
            if (self.stopping and !login.driver_stopped and login.activeCount() == 0) login.stopDriver(self.now);
            // The storage stops beside the Valkey driver, once no callback can still link; a
            // sweep job still running ends with `error.ConnectionLost` and goes back to it.
            if (self.storage) |storage| {
                if (login.driver_stopped and !storage.stopping) storage.stop(self.now);
            }
        }

        /// Lets the jobs' owner submit, ticks the Postgres driver, and hands every job the
        /// driver ended to the login when it is the login's, or else to the jobs' owner.
        fn tickStorage(self: *Self) void {
            comptime assert(routing);
            const storage = self.storage orelse return;
            const login = self.login.?;
            assert(self.ticks > 0);
            if (self.storage_jobs) |jobs| jobs.tick(jobs.context, storage, self.now);
            storage.tick(self.now);
            var taken: u32 = 0;
            while (taken < pg_driver.jobs_max) : (taken += 1) {
                const done = storage.nextDone() orelse break;
                if (login.holdsJob(done.tag)) {
                    login.onStored(done);
                } else {
                    // Only the login and the jobs' owner submit while serving.
                    const jobs = self.storage_jobs.?;
                    jobs.done(jobs.context, done, self.now);
                }
            }
        }

        /// Writes `reply` into a buffer from the pool and sends it, or, with the pool empty
        /// or others waiting already, queues behind them: each takes a buffer in the order
        /// it asked (`serveWaiters`), so none waits for ever while later ones are served.
        fn startReply(self: *Self, index: u32, reply: Reply) void {
            const conn = self.connAt(index);
            assert(conn.operation == null); // Half-duplex: the receive came back first.
            assert(conn.response == null and conn.retry == null and conn.waiting == null);
            if (self.free_count == 0 or self.waiters_count > 0) {
                assert(self.waiters_count < self.waiters.len); // At most one slot per entry.
                const tail = (self.waiters_head + self.waiters_count) % self.waitersLen();
                self.waiters[tail] = @intCast(index);
                self.waiters_count += 1;
                conn.waiting = reply;
                self.counts.buffer_waits += 1;
                return;
            }
            self.sendReply(index, reply);
        }

        fn waitersLen(self: *const Self) u32 {
            assert(self.waiters.len == self.conns.len);
            assert(self.waiters_count <= self.waiters.len);
            return @intCast(self.waiters.len);
        }

        /// Hands free buffers to the waiting connections, first come first served. At most
        /// one step per waiter.
        fn serveWaiters(self: *Self) void {
            const count_before = self.waiters_count;
            var served: u32 = 0;
            while (self.free_count > 0 and self.waiters_count > 0) : (served += 1) {
                assert(served < count_before);
                const index: u32 = self.waiters[self.waiters_head];
                self.waiters_head = (self.waiters_head + 1) % self.waitersLen();
                self.waiters_count -= 1;
                const conn = self.connAt(index);
                const reply = conn.waiting.?; // A dropped waiter left the queue.
                conn.waiting = null;
                self.sendReply(index, reply);
            }
            assert(self.waiters_count == count_before - served);
        }

        /// Takes `index` out of the waiting queue, keeping the others' order: its deadline
        /// dropped it. At most one step per waiter.
        fn removeWaiter(self: *Self, index: u32) void {
            const count_before = self.waiters_count;
            assert(count_before > 0);
            const len = self.waitersLen();
            var kept: u32 = 0;
            var step: u32 = 0;
            while (step < count_before) : (step += 1) {
                const waiter = self.waiters[(self.waiters_head + step) % len];
                if (waiter == index) continue;
                self.waiters[(self.waiters_head + kept) % len] = waiter;
                kept += 1;
            }
            // It was there exactly once.
            assert(kept == count_before - 1);
            self.waiters_count = kept;
        }

        /// Takes a free buffer, writes `reply` into it and sends it.
        fn sendReply(self: *Self, index: u32, reply: Reply) void {
            const conn = self.connAt(index);
            assert(self.free_count > 0);
            assert(conn.response == null and conn.waiting == null);
            self.free_count -= 1;
            const buffer = self.free[self.free_count];
            conn.waiting = null;
            conn.response = buffer;
            conn.sent = 0;
            conn.after = switch (reply) {
                .respond, .login => |after| after,
                .refusal => .close,
            };
            conn.response_len = self.writeReply(index, reply, self.responseBuffer(buffer));
            assert(conn.response_len > 0 and conn.response_len <= response_size);
            self.submitSend(index);
        }

        /// The response for `reply`, written into `buffer`; returns its length. A page is
        /// routed from the request still whole in the connection's buffer, parsed again
        /// from its start with a scan of its own.
        fn writeReply(self: *Self, index: u32, reply: Reply, buffer: []u8) u32 {
            const conn = self.connAt(index);
            assert(buffer.len == response_size);
            const response: http_response.Response = switch (reply) {
                .refusal => |status| .{ .status = status, .close = true },
                .respond => |after| respond: {
                    assert(conn.head_len > 0 and conn.request_len <= conn.filled);
                    var scan: http_request.HeadScan = .{};
                    const head = self.requestBuffer(index)[0..conn.head_len];
                    // It parsed when it arrived, and its bytes haven't changed since.
                    const request = http_request.parse(head, &scan) catch |err| {
                        std.debug.panic("server: a parsed head failed to parse again: {t}", .{err});
                    };
                    assert(request.head_len == conn.head_len);
                    // The client named when the head parsed is this request's.
                    assert(std.meta.eql(conn.client, client_ip.fromRequest(&request)));
                    var routed = router.route(&request);
                    routed.close = after == .close;
                    break :respond routed;
                },
                // Only a login server starts a login reply.
                .login => |after| if (routing) self.loginAnswer(index, after) else unreachable,
            };
            // The router's pages and every refusal fit a buffer, checked at compile time
            // there and in the writer, so a failure here is a bug in one of them.
            const len = http_response.write(buffer, response) catch |err| {
                std.debug.panic("server: a {d} response didn't fit its buffer: {t}", .{ @backingInt(response.status), err });
            };
            // The login's answer is written: its wait is done.
            if (routing) {
                if (reply == .login) self.login.?.release(index);
            }
            assert(len > 0);
            return len;
        }

        fn loginAnswer(self: *Self, index: u32, after: machine.After) http_response.Response {
            comptime assert(routing);
            assert(!self.connAt(index).login);
            var answer = self.login.?.response(index);
            answer.close = after == .close;
            // Only a page and an error carry a body, and it fits a buffer (login.zig checks).
            assert(answer.body.len == 0 or answer.status == .ok or @backingInt(answer.status) >= 400);
            return answer;
        }

        /// Gives the connection's response buffer back to the pool, if it holds one. Never
        /// while a send in flight may still read it.
        fn returnBuffer(self: *Self, conn: *Conn) void {
            assert(self.free_count <= self.free.len);
            assert(conn.waiting == null); // A waiter holds no buffer.
            const buffer = conn.response orelse return;
            assert(conn.operation == null);
            assert(self.table.get(conn.peer).sends_in_flight == 0);
            assert(self.free_count < self.free.len);
            self.free[self.free_count] = buffer;
            self.free_count += 1;
            conn.response = null;
            conn.response_len = 0;
            conn.sent = 0;
        }

        fn submitReceive(self: *Self, index: u32) void {
            const conn = self.connAt(index);
            assert(conn.operation == null and conn.retry == null);
            // A request that fills the buffer is whole or refused before another receive.
            assert(conn.filled < request_size);
            const into = self.requestBuffer(index)[conn.filled..];
            const operation: io.Operation = .{ .receive = .{ .peer = conn.peer, .buffer = into } };
            if (self.submitted(conn, .{ .id = self.nextId(index), .operation = operation })) {
                self.counts.receives += 1;
            }
        }

        fn submitSend(self: *Self, index: u32) void {
            const conn = self.connAt(index);
            assert(conn.operation == null and conn.retry == null);
            assert(conn.sent < conn.response_len);
            const buffer = self.responseBuffer(conn.response.?);
            const bytes = buffer[conn.sent..conn.response_len];
            const operation: io.Operation = .{ .send = .{ .peer = conn.peer, .bytes = bytes } };
            if (self.submitted(conn, .{ .id = self.nextId(index), .operation = operation })) {
                self.counts.sends += 1;
            }
        }

        fn submitCancel(self: *Self, index: u32) void {
            const conn = self.connAt(index);
            assert(conn.cancel == null and conn.retry == null);
            assert(self.table.get(conn.peer).state == .closing);
            // A cancel goes only while a receive or send is in flight for it to reach.
            assert(operationInFlight(self.table.get(conn.peer)));
            const operation: io.Operation = .{ .cancel = .{ .peer = conn.peer } };
            if (self.submitted(conn, .{ .id = self.nextId(index), .operation = operation })) {
                self.counts.cancels += 1;
            }
        }

        /// Submits `submission` for `conn`, recording its id, or records a refusal to submit
        /// again on the next tick. Returns whether it went in.
        fn submitted(self: *Self, conn: *Conn, submission: io.Submission) bool {
            const kind: io.Kind = submission.operation;
            assert(kind == .send or kind == .receive or kind == .cancel);
            self.io.submit(submission) catch |err| switch (err) {
                error.QueueFull, error.SlotsKeptForAccepts, error.CancelsFull => {
                    self.retryLater(conn, kind);
                    self.counts.retries += 1;
                    return false;
                },
                // The contract refuses only an accept with AcceptTooSoon.
                error.AcceptTooSoon => unreachable,
            };
            if (kind == .cancel) conn.cancel = submission.id else conn.operation = submission.id;
            assert(conn.retry == null);
            return true;
        }

        /// Records a refused submission, or a completion that said Backpressure, to go again
        /// on a later tick.
        fn retryLater(self: *Self, conn: *Conn, kind: io.Kind) void {
            assert(kind == .send or kind == .receive or kind == .cancel);
            assert(conn.retry == null);
            conn.retry = kind;
            conn.retry_tick = self.ticks;
        }

        /// Submits again what was refused, or said Backpressure, on an earlier tick.
        fn resubmit(self: *Self, index: u32) void {
            const conn = self.connAt(index);
            const kind = conn.retry orelse return;
            assert(conn.retry_tick <= self.ticks);
            if (conn.retry_tick == self.ticks) return; // Next tick, as the machine says.
            conn.retry = null;
            switch (kind) {
                .receive => self.submitReceive(index),
                .send => self.submitSend(index),
                .cancel => self.submitCancel(index),
                .accept, .execute, .connect => unreachable, // `retryLater` takes none of these.
            }
            assert(conn.retry == null or conn.retry_tick == self.ticks);
        }

        fn onReceived(self: *Self, index: u32, result: io.ReceiveError!u32) void {
            const conn = self.connAt(index);
            const state = self.table.get(conn.peer).state;
            // Half-duplex: a receive goes only to a connection reading, or one closing.
            assert(state != .free and state != .writing);
            assert(!self.table.get(conn.peer).receiving);
            const count = result catch |err| switch (err) {
                error.Backpressure => if (state == .closing) return self.apply(index, .receive_ended) else {
                    self.retryLater(conn, .receive);
                    self.counts.retries += 1;
                    return self.apply(index, .retry);
                },
                error.PeerDown, error.Canceled => return self.apply(index, .receive_ended),
            };
            if (count == 0) return self.apply(index, .receive_ended);
            assert(count <= request_size - conn.filled);
            // Counted as received either way, so the count matches the I/O type's.
            self.counts.bytes_received += count;
            // A closing connection's bytes are ignored.
            if (state == .closing) return self.apply(index, .{ .received = .head_short });
            conn.filled += count;
            self.apply(index, .{ .received = self.classify(index) });
        }

        /// What the request buffer holds now, as the state machine names it: parsing the
        /// head until it ends, then counting the body in.
        fn classify(self: *Self, index: u32) machine.Received {
            const conn = self.connAt(index);
            assert(conn.filled > 0 and conn.filled <= request_size);
            if (conn.head_len == 0) {
                const buffer = self.requestBuffer(index)[0..conn.filled];
                const request = http_request.parse(buffer, self.table.headScan(conn.peer)) catch |err| {
                    const status = http_response.statusForParseError(err) orelse return .head_short;
                    self.counts.refusals += 1;
                    return .{ .invalid = status };
                };
                conn.head_len = request.head_len;
                conn.request_len = request.head_len + request.content_length;
                conn.after = if (requestCloses(&request)) .close else .keep_open;
                self.nameClient(conn, &request);
            }
            assert(conn.head_len > 0 and conn.request_len <= request_size);
            if (conn.filled < conn.request_len) return .body_short;
            conn.requests += 1;
            self.counts.requests += 1;
            assert(conn.requests <= self.settings.requests_max);
            // Bytes past the request's end are another request: no pipelining, so close.
            const pipelined = conn.filled > conn.request_len;
            const last = conn.requests == self.settings.requests_max;
            // A stopping server answers, then closes: nothing waits for another request.
            return .{ .complete = if (last or pipelined or self.stopping) .close else conn.after };
        }

        /// Names the client of the request whose head just parsed, from its X-Real-IP, and
        /// counts which way it went; a fallback to the peer is logged, paced.
        fn nameClient(self: *Self, conn: *Conn, request: *const http_request.Request) void {
            assert(conn.head_len == request.head_len and conn.head_len > 0);
            // Named once per request: `next_request` clears it.
            assert(std.meta.eql(conn.client, client_none));
            const named_before = self.clientsNamed();
            const client = client_ip.fromRequest(request);
            conn.client = client;
            switch (client) {
                .address => self.counts.client_addresses += 1,
                .peer => |reason| {
                    switch (reason) {
                        .missing => self.counts.client_missing += 1,
                        .empty => self.counts.client_empty += 1,
                        .list => self.counts.client_list += 1,
                        .invalid => self.counts.client_invalid += 1,
                    }
                    if (self.fallback_log.record(self.now, reason)) |line| {
                        std.log.info("request: {d} without one address in X-Real-IP, the latest {t}; " ++
                            "named as the proxy's own", .{ line.since, line.latest });
                    }
                },
            }
            assert(self.clientsNamed() == named_before + 1);
        }

        /// Heads parsed whose client was named, either way. Every fallback counted by reason
        /// went through the log's pacing too.
        fn clientsNamed(self: *const Self) u64 {
            const fallbacks = self.counts.client_missing + self.counts.client_empty +
                self.counts.client_list + self.counts.client_invalid;
            assert(fallbacks == self.fallback_log.fallbacks);
            assert(self.fallback_log.lines <= fallbacks);
            return self.counts.client_addresses + fallbacks;
        }

        fn onSent(self: *Self, index: u32, result: io.SendError!u32) void {
            const conn = self.connAt(index);
            const state = self.table.get(conn.peer).state;
            assert(state == .writing or state == .closing);
            assert(conn.response != null and conn.sent < conn.response_len);
            const sent = result catch |err| switch (err) {
                error.Backpressure => if (state == .closing) return self.apply(index, .send_failed) else {
                    self.retryLater(conn, .send);
                    self.counts.retries += 1;
                    return self.apply(index, .retry);
                },
                error.PeerDown, error.Canceled => return self.apply(index, .send_failed),
            };
            assert(sent <= conn.response_len - conn.sent);
            conn.sent += sent;
            self.counts.bytes_sent += sent;
            if (conn.sent < conn.response_len) return self.apply(index, .sent_part);
            self.counts.responses += 1;
            // A response begun before the stop may have kept its connection open; stopping,
            // the connection closes after it all the same, rather than wait idle.
            self.apply(index, .{ .sent_all = if (self.stopping) .close else conn.after });
        }

        /// Drops the connection when something is in flight; otherwise drained follows on
        /// this tick's pass. A submission waiting for a later tick waits no more: closing
        /// takes nothing new but a cancel.
        fn dropConn(self: *Self, index: u32) void {
            const conn = self.connAt(index);
            assert(self.table.get(conn.peer).state == .closing);
            if (conn.retry) |kind| if (kind != .cancel) {
                conn.retry = null;
                // Nothing in flight reads a buffer held for a refused send.
                if (kind == .send) self.returnBuffer(conn);
            };
            if (conn.waiting) |reply| {
                self.removeWaiter(index);
                conn.waiting = null;
                self.counts.waits_dropped += 1;
                // Answered, but never written.
                if (routing) {
                    if (reply == .login) self.login.?.abandon(index);
                }
            }
            if (routing) {
                if (conn.login) {
                    conn.login = false;
                    self.login.?.abandon(index);
                }
            }
            if (!self.table.get(conn.peer).busy()) return;
            self.counts.drops += 1;
            self.io.drop(conn.peer) catch |err| switch (err) {
                error.DropsExhausted => {
                    self.counts.exhausted += 1;
                    // A cancel already going, or due, covers it.
                    if (conn.cancel == null and conn.retry == null) conn.exhausted = true;
                },
            };
            assert(!conn.exhausted or self.table.get(conn.peer).drops_failed == constants.io_drop_attempts_max);
        }

        fn release(self: *Self, index: u32) void {
            const conn = self.connAt(index);
            const peer = conn.peer;
            assert(conn.operation == null and conn.cancel == null and conn.retry == null);
            assert(conn.response == null and self.table.get(peer).state == .closing);
            assert(!self.table.get(peer).busy());
            self.io.release(peer) catch |err| switch (err) {
                // Drained means nothing is in flight.
                error.OperationsInFlight => unreachable,
            };
            self.counts.releases += 1;
            self.conns[index] = null;
            assert(self.table.lookup(peer) == null);
        }

        /// One bounded pass over the table: what was refused goes again, then the machine
        /// gets each drop that ran out while something is still in flight, each deadline
        /// that passed, and each closing connection with nothing left in flight. This
        /// tick's completions came in before it, so a receive or send that came back since
        /// its drops ran out, or since its cancel was refused, leaves nothing to cancel.
        fn sweep(self: *Self) void {
            assert(self.table.count() <= self.conns.len);
            var index: u32 = 0;
            var live: u32 = 0;
            while (index < self.conns.len) : (index += 1) {
                if (self.conns[index] == null) continue;
                live += 1;
                const conn = self.connAt(index);
                const reachable = operationInFlight(self.table.get(conn.peer));
                if (conn.retry == .cancel and !reachable) {
                    conn.retry = null;
                    self.counts.cancels_given_up += 1;
                }
                self.resubmit(index);
                if (conn.exhausted) {
                    conn.exhausted = false;
                    if (reachable) self.apply(index, .drop_exhausted) else self.counts.exhausted_settled += 1;
                }
                if (conn.deadline) |deadline| if (self.now >= deadline) {
                    switch (self.table.get(conn.peer).state) {
                        .free => unreachable, // A live entry is never free.
                        .idle, .reading_head, .reading_body => self.counts.deadlines_reading += 1,
                        .writing => self.counts.deadlines_writing += 1,
                        .closing => self.counts.deadlines_closing += 1,
                    }
                    self.apply(index, .deadline);
                };
                const entry = self.table.get(conn.peer);
                // A refused cancel still owed has its receive or send in flight.
                assert(conn.retry != .cancel or operationInFlight(entry));
                const drained = !entry.busy() and conn.retry == null and !conn.exhausted;
                if (entry.state == .closing and drained) self.apply(index, .drained);
            }
            // Only `drained` frees an entry, after it was counted here.
            assert(live >= self.table.accepted);
        }

        /// Keeps one accept in flight while accepting, once any wait after a Backpressure
        /// is over. A refusal waits for the next tick.
        fn keepAccepting(self: *Self) void {
            assert(self.accept == null or (self.accept.? & index_mask) == accept_index);
            if (!self.accepting or self.accept != null) return;
            if (self.accept_resume_at) |resume_at| {
                if (self.now < resume_at) return;
                self.accept_resume_at = null;
            }
            const id = self.nextId(accept_index);
            const operation: io.Operation = .{ .accept = .{ .listener = self.listener } };
            self.io.submit(.{ .id = id, .operation = operation }) catch |err| switch (err) {
                // Tried again on the next tick.
                error.QueueFull => return,
                error.AcceptTooSoon => {
                    self.counts.accept_too_soon += 1;
                    return;
                },
                // The contract never refuses an accept so.
                error.SlotsKeptForAccepts, error.CancelsFull => unreachable,
            };
            self.accept = id;
            assert(self.accept_resume_at == null);
        }

        /// Every connection keeps the rules its state sets, as the table counts it. For
        /// tests and simulations, after a tick; at most one step per entry.
        pub fn checkInvariants(self: *const Self) void {
            var live: u32 = 0;
            var waiting: u32 = 0;
            for (self.conns, 0..) |maybe, index| {
                const conn = maybe orelse continue;
                live += 1;
                assert(self.table.lookup(conn.peer) != null);
                const entry = self.table.lookup(conn.peer).?;
                assert(@as(connections.IdParts, @bitCast(conn.peer)).index == index);
                // Half-duplex: one receive or one send at most, as the table counts them.
                assert(!(entry.receiving and entry.sends_in_flight > 0) and entry.sends_in_flight <= 1);
                assert((conn.operation != null) == (entry.receiving or entry.sends_in_flight == 1));
                assert((conn.cancel != null) == entry.cancel_in_flight);
                assert(conn.waiting == null or (conn.response == null and conn.retry == null));
                // A request waiting for the login holds nothing and has nothing in flight.
                assert(!conn.login or (conn.response == null and conn.waiting == null and conn.operation == null));
                // No client is named before a head parses.
                assert(conn.head_len > 0 or std.meta.eql(conn.client, client_none));
                switch (entry.state) {
                    .free => unreachable,
                    .idle, .reading_head, .reading_body => {
                        assert(entry.receiving or conn.retry == .receive);
                        assert(conn.response == null and !entry.canceled);
                    },
                    .writing => assert(entry.sends_in_flight == 1 or conn.retry == .send or conn.waiting != null or
                        conn.login),
                    .closing => assert((conn.retry == null or conn.retry.? == .cancel) and conn.waiting == null),
                }
                if (conn.waiting != null) waiting += 1;
            }
            // The table's other entries are the login driver's connections.
            assert(live == self.table.accepted);
            assert(waiting == self.waiters_count);
            // Every whole request had its client named when its head parsed.
            assert(self.clientsNamed() >= self.counts.requests);
            assert(self.free_count == 0 or self.waiters_count == 0);
        }
    };
}

/// Whether a receive or send is in flight on `entry`: what a cancel reaches. A cancel in
/// flight beside it doesn't count.
fn operationInFlight(entry: *const connections.Entry) bool {
    assert(entry.sends_in_flight <= 1); // Half-duplex.
    assert(!(entry.receiving and entry.sends_in_flight > 0));
    return entry.receiving or entry.sends_in_flight > 0;
}

/// Whether a request asks the server to close after answering it: HTTP/1.0, or a
/// Connection field of "close".
fn requestCloses(request: *const http_request.Request) bool {
    assert(request.head_len > 0);
    assert(request.header_count <= constants.http_headers_max);
    if (request.version == .http_1_0) return true;
    const value = request.header("Connection") orelse return false;
    return std.ascii.eqlIgnoreCase(value, "close");
}

// ---- Tests ----------------------------------------------------------------------------

const testing = std.testing;
const builtin = @import("builtin");
const linux = std.os.linux;
const Sim = io.sim.Sim;

/// What every simulated client sends, a byte at a time, then it closes: a GET of the page
/// and a POST and a HEAD kept alive, then a method the server doesn't answer, refused.
const request_get = "GET / HTTP/1.1\r\nHost: a\r\n\r\n";
const request_post = "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\nok";
const request_head = "HEAD /x HTTP/1.1\r\nHost: a\r\n\r\n";
const request_refused = "BREW / HTTP/1.1\r\nHost: a\r\n\r\n";
const client_stream = request_get ++ request_post ++ request_head ++ request_refused;
/// Requests a client's stream holds that are answered, and the one refused.
const client_answered: u32 = 3;

/// The bytes the server sends one client that sent its whole stream: the router's answer
/// to each request kept alive, then the refusal, which closes.
fn clientResponseBytes() !u64 {
    comptime assert(client_stream.len < constants.http_request_size_max);
    assert(client_answered + 1 == std.mem.count(u8, client_stream, " HTTP/1.1\r\n"));
    var buffer: [2048]u8 = undefined;
    var total: u64 = 0;
    for ([_][]const u8{ request_get, request_post, request_head }) |text| {
        var scan: http_request.HeadScan = .{};
        const request = try http_request.parse(text, &scan);
        total += try http_response.write(&buffer, router.route(&request));
    }
    var scan: http_request.HeadScan = .{};
    const refused = http_request.parse(request_refused, &scan);
    try testing.expectError(error.MethodUnsupported, refused);
    const status = http_response.statusForParseError(error.MethodUnsupported).?;
    total += try http_response.write(&buffer, .{ .status = status, .close = true });
    return total;
}

/// A simulated run: the table, the simulator and the loop, set up in place because the
/// simulator and the loop keep pointers to the table and to each other.
const SimRun = struct {
    startup: StartupAllocator,
    /// Taken during startup; frees everything at shutdown.
    gpa: std.mem.Allocator,
    table: Table,
    sim: Sim,
    server: Server(Sim),

    const listener: io.Socket = 3;

    fn budget(capacity: u32, buffers: u32) u64 {
        assert(capacity > 0 and capacity <= constants.connection_table_size_max);
        assert(buffers > 0 and buffers <= constants.http_response_buffers_max);
        const per_connection: u64 = connections.entry_bytes + @sizeOf(?Conn) + request_size + @sizeOf(u16);
        return per_connection * capacity + @as(u64, buffers) * (response_size + @sizeOf(u16));
    }

    fn setUp(run: *SimRun, seed: u64, faults: Faults, capacity: u32, buffers: u32, settings: Settings) !void {
        try run.setUpStream(seed, faults, client_stream, capacity, buffers, settings);
    }

    /// As `setUp`, with every client sending `stream`, a byte at a time, instead.
    fn setUpStream(
        run: *SimRun,
        seed: u64,
        faults: Faults,
        stream: []const u8,
        capacity: u32,
        buffers: u32,
        settings: Settings,
    ) !void {
        assert(capacity > 0 and buffers > 0);
        assert(stream.len > 0);
        assert(faults.percent <= constants.sim_fault_percent_max);
        run.startup = .init(testing.allocator, budget(capacity, buffers));
        run.gpa = run.startup.allocator();
        run.table = try Table.init(run.gpa, capacity);
        run.sim = .init(seed, faults.percent);
        run.sim.setDropFaults(faults.stick_percent, faults.drop_fail_percent);
        run.sim.setClientStream(stream, 1);
        if (faults.stranger_percent > 0) run.sim.setStrangers(faults.stranger_percent);
        run.sim.attachTable(&run.table);
        run.server = try .init(&run.startup, &run.sim, &run.table, listener, buffers, settings);
        // Exactly the bytes counted: nothing hidden.
        try testing.expectEqual(budget(capacity, buffers), run.startup.bytes_live);
        run.startup.finishStartup();
    }

    /// `accepting` ticks, then ticks without accepting until nothing is left, checking the
    /// loop's invariants after each.
    fn drive(run: *SimRun, accepting: u32) !void {
        assert(accepting < constants.sim_ticks_max);
        assert(run.sim.ticks == 0 and run.server.accepting);
        var tick: u32 = 0;
        while (tick < accepting) : (tick += 1) run.step();
        run.server.stopAccepting();
        try run.finish(tick);
    }

    /// Ticks until nothing is left, from tick `first`, then checks every entry was released
    /// and both sides counted the same bytes.
    fn finish(run: *SimRun, first: u32) !void {
        assert(!run.server.accepting);
        var tick = first;
        while (!run.server.finished() or run.sim.in_flight > 0) : (tick += 1) {
            if (tick == constants.sim_ticks_max - 1) return error.TestUnexpectedResult;
            run.step();
        }
        try testing.expectEqual(@as(u32, 0), run.table.count());
        try testing.expectEqual(run.server.counts.accepts, run.server.counts.releases);
        try testing.expectEqual(run.server.counts.releases, run.sim.released);
        try testing.expectEqual(run.sim.bytes_sent, run.server.counts.bytes_sent);
        try testing.expectEqual(run.sim.bytes_received, run.server.counts.bytes_received);
        // The loop waits out every Backpressure itself, so no accept was early.
        try testing.expectEqual(@as(u64, 0), run.sim.accept_wait.refused);
        try testing.expectEqual(@as(u64, 0), run.server.counts.accept_too_soon);
    }

    /// What `driveStop` saw at the stop: the connections open, and the responses sent so far.
    const AtStop = struct {
        open: u32,
        responses: u64,
    };

    /// `accepting` ticks, then `Server.stop`, then ticks until nothing is left, which must
    /// take no longer than `Settings.stopNs` of the I/O type's clock.
    fn driveStop(run: *SimRun, accepting: u32) !AtStop {
        assert(accepting < constants.sim_ticks_max);
        assert(run.sim.ticks == 0 and run.server.accepting);
        var tick: u32 = 0;
        while (tick < accepting) : (tick += 1) run.step();
        const at_stop: AtStop = .{ .open = run.table.count(), .responses = run.server.counts.responses };
        const stopped_at = run.server.now;
        run.server.stop();
        try testing.expect(!run.server.accepting and run.server.stopping);
        try run.finish(tick);
        try testing.expect(run.server.now - stopped_at <= run.server.settings.stopNs());
        return at_stop;
    }

    fn step(run: *SimRun) void {
        const ticks_before = run.sim.ticks;
        assert(ticks_before < constants.sim_ticks_max);
        run.sim.tick();
        _ = run.server.tick();
        run.server.checkInvariants();
        assert(run.sim.ticks == ticks_before + 1);
    }

    fn tearDown(run: *SimRun) void {
        assert(run.sim.in_flight == 0);
        run.startup.beginShutdown();
        run.server.deinit(run.gpa);
        run.table.deinit(run.gpa);
        assert(run.startup.bytes_live == 0);
    }
};

const Faults = struct {
    percent: u8 = 0,
    stick_percent: u8 = 0,
    drop_fail_percent: u8 = 0,
    stranger_percent: u8 = 0,
};

/// Deadlines in ticks of simulated time, so a run sees each many times: a byte takes at
/// most `sim_completion_delay_ticks_max` ticks, so a request of under 60 bytes arrives
/// within the read deadline unless its client goes silent.
fn simSettings(write_ticks: u64) Settings {
    assert(write_ticks > 0);
    const result: Settings = .{
        .idle_ns = 1_000 * constants.tick_ns,
        .read_ns = 1_500 * constants.tick_ns,
        .write_ns = write_ticks * constants.tick_ns,
    };
    assert(request_post.len * (constants.sim_completion_delay_ticks_max + 1) * constants.tick_ns < result.read_ns);
    return result;
}

/// The simulator holds every slot of the ring, so runs live in static memory rather than
/// on the stack.
var sim_runs: [1]SimRun = undefined;

test "server: byte-at-a-time clients get every answer and the refusal, then every entry is released" {
    const run = &sim_runs[0];
    try run.setUp(1, .{}, 16, 4, simSettings(400));
    // Torn down only on success: a failed run leaks, which the test allocator reports,
    // rather than stopping the whole test binary on a teardown assertion.
    try run.drive(3_000);
    const counts = run.server.counts;
    run.tearDown();
    // With no faults every client sends its whole stream and gets all four answers.
    try testing.expect(counts.accepts > 16); // Entries were reused.
    try testing.expect(counts.accept_failures > 0); // The table filled: arrivals were refused.
    try testing.expectEqual(counts.accepts * client_answered, counts.requests);
    try testing.expectEqual(counts.accepts, counts.refusals);
    try testing.expectEqual(counts.accepts * (client_answered + 1), counts.responses);
    try testing.expectEqual(counts.accepts * try clientResponseBytes(), counts.bytes_sent);
    try testing.expectEqual(counts.accepts * client_stream.len, counts.bytes_received);
    // Nothing was late, dropped or refused for room.
    const late = counts.deadlines_reading + counts.deadlines_writing + counts.deadlines_closing;
    try testing.expectEqual(@as(u64, 0), late + counts.drops + counts.retries + counts.cancels);
}

test "server: strangers are refused at the accept and never served, while the proxy's clients get every answer" {
    const run = &sim_runs[0];
    try run.setUp(5, .{ .stranger_percent = 30 }, 16, 4, simSettings(400));
    try run.drive(3_000);
    const counts = run.server.counts;
    const refused = run.sim.peer_check.refused;
    run.tearDown();
    // Every refusal the simulator made reached the loop, which counted it as a failed
    // accept and kept accepting.
    try testing.expect(refused > 0);
    try testing.expectEqual(refused, counts.accept_refused_peers);
    try testing.expect(counts.accept_failures >= counts.accept_refused_peers);
    // A stranger takes no entry, so only the proxy's clients were served, each in full.
    try testing.expect(counts.accepts > 16);
    try testing.expectEqual(counts.accepts * client_answered, counts.requests);
    try testing.expectEqual(counts.accepts * (client_answered + 1), counts.responses);
    try testing.expectEqual(counts.accepts * client_stream.len, counts.bytes_received);
}

/// Requests as a client of nginx might send them with X-Real-IP spoofed, had nginx not
/// replaced it: one address of each kind, then a list, an empty field, a word, and only
/// the fields the server must never read. Then a refused request, which closes.
const spoofed_requests = [_][]const u8{
    "GET / HTTP/1.1\r\nHost: a\r\nX-Real-IP: 192.0.2.7\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nx-real-ip: 2001:db8::7\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-Real-IP: 192.0.2.7, 198.51.100.9\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-Real-IP:\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-Real-IP: unknown\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-Forwarded-For: 203.0.113.5\r\nCF-Connecting-IP: 203.0.113.6\r\n\r\n",
};
const spoofed_stream = spoofed: {
    var stream: []const u8 = "";
    for (spoofed_requests) |text| stream = stream ++ text;
    break :spoofed stream ++ request_refused;
};

test "server: spoofed X-Real-IP fields and strangers: one address names the client, anything else is the peer's, and all are answered alike" {
    comptime assert(spoofed_stream.len < constants.http_request_size_max);
    const run = &sim_runs[0];
    // Strangers are refused at the accept, so only nginx's connections carry a field.
    try run.setUpStream(10, .{ .stranger_percent = 30 }, spoofed_stream, 16, 4, simSettings(400));
    // Each answer is checked against the client named for it (`writeReply`).
    try run.drive(4_000);
    const counts = run.server.counts;
    const log = run.server.fallback_log;
    const refused_peers = run.sim.peer_check.refused;
    // The simulated clock starts at 0.
    const span_ns = run.server.now;
    run.tearDown();
    try testing.expect(counts.accepts > 16);
    try testing.expect(refused_peers > 0 and refused_peers == counts.accept_refused_peers);
    // Every client sent its whole stream and got every answer, the refusal last.
    try testing.expectEqual(counts.accepts * spoofed_requests.len, counts.requests);
    try testing.expectEqual(counts.accepts, counts.refusals);
    try testing.expectEqual(counts.accepts * (spoofed_requests.len + 1), counts.responses);
    try testing.expectEqual(counts.accepts * spoofed_stream.len, counts.bytes_received);
    // Each request was named once, as its field says.
    try testing.expectEqual(counts.accepts * 2, counts.client_addresses);
    try testing.expectEqual(counts.accepts, counts.client_list);
    try testing.expectEqual(counts.accepts, counts.client_empty);
    try testing.expectEqual(counts.accepts, counts.client_invalid);
    try testing.expectEqual(counts.accepts, counts.client_missing);
    // Only the fallbacks reached the log. The run spans several of the log's intervals,
    // so it logged more than one line, and summed the rest into them.
    try testing.expectEqual(counts.accepts * 4, log.fallbacks);
    try testing.expect(span_ns > 2 * constants.client_ip_fallback_log_interval_ns);
    try testing.expect(log.lines > 1 and log.lines < log.fallbacks);
    try testing.expect(log.lines <= span_ns / constants.client_ip_fallback_log_interval_ns + 1);
    // The answer never depends on the field: the server sent every client the page for
    // each request, then the refusal, and nothing else.
    var buffer: [2048]u8 = undefined;
    var per_client: u64 = 0;
    for (spoofed_requests) |text| per_client += (try expectedResponse(text, false, &buffer)).len;
    const status = http_response.statusForParseError(error.MethodUnsupported).?;
    per_client += try http_response.write(&buffer, .{ .status = status, .close = true });
    try testing.expectEqual(counts.accepts * per_client, counts.bytes_sent);
}

test "server: a stop closes idle connections at once, well before their idle deadline" {
    const run = &sim_runs[0];
    // Receives stick, as on clients gone silent, so at the stop some connections wait idle
    // on a receive that never comes back, and with this seed so does the one the accept in
    // flight at the stop brings. Their idle deadline is far past the stop's bound, so only
    // the stop closing them lets the run end within it (driveStop checks).
    var settings = simSettings(400);
    settings.idle_ns = 50_000 * constants.tick_ns;
    try run.setUp(14, .{ .stick_percent = 30 }, 16, 4, settings);
    const at_stop = try run.driveStop(300);
    const counts = run.server.counts;
    run.tearDown();
    try testing.expect(settings.stopNs() < settings.idle_ns);
    try testing.expect(at_stop.open > 0); // The stop met open connections.
    // Each connection open at the stop, and the one the accept in flight may still bring,
    // gets at most one more answer, and that answer closes it.
    try testing.expect(counts.responses - at_stop.responses <= at_stop.open + 1);
    try testing.expect(counts.drops > 0); // Stuck receives were dropped to close them.
}

test "server: after a stop, a client part way through its stream gets one answer that closes" {
    const run = &sim_runs[0];
    // The idle deadline is far past the stop's bound, so a connection that went back to
    // idle after an answer, rather than closing, would hold the run past it.
    var settings = simSettings(400);
    settings.idle_ns = 50_000 * constants.tick_ns;
    try run.setUp(6, .{}, 16, 4, settings);
    // Clients send their whole four-request stream, so at the stop every connection has
    // more to send: each may be answered once more, and that answer must close it.
    const at_stop = try run.driveStop(150);
    const counts = run.server.counts;
    run.tearDown();
    try testing.expect(at_stop.open > 0);
    try testing.expect(counts.responses - at_stop.responses <= at_stop.open + 1);
    // Fewer answers than whole streams would get: the stop cut them short.
    try testing.expect(counts.responses < counts.accepts * (client_answered + 1));
}

test "server: the request limit closes a connection after its last allowed answer" {
    const run = &sim_runs[0];
    var settings = simSettings(400);
    settings.requests_max = 2;
    try run.setUp(3, .{}, 16, 4, settings);
    try run.drive(2_000);
    const counts = run.server.counts;
    run.tearDown();
    // Each client gets the page and the POST's answer; the second closes, so the HEAD and
    // the refused request are never read.
    try testing.expectEqual(counts.accepts * 2, counts.requests);
    try testing.expectEqual(counts.accepts * 2, counts.responses);
    try testing.expectEqual(@as(u64, 0), counts.refusals);
    try testing.expectEqual(counts.accepts * (request_get.len + request_post.len), counts.bytes_received);
}

test "server: one response buffer for many connections: each waits its turn, and all are answered" {
    const run = &sim_runs[0];
    try run.setUp(2, .{}, 32, 1, simSettings(2_000));
    try run.drive(2_000);
    const counts = run.server.counts;
    run.tearDown();
    try testing.expect(counts.buffer_waits > 0);
    try testing.expectEqual(counts.accepts * (client_answered + 1), counts.responses);
    try testing.expectEqual(counts.accepts * try clientResponseBytes(), counts.bytes_sent);
    try testing.expectEqual(@as(u64, 0), counts.deadlines_writing + counts.waits_dropped);
}

test "server: a connection whose write deadline passes while it waits for a buffer is dropped and released" {
    const run = &sim_runs[0];
    // One buffer for 32 connections, and a write deadline shorter than the queue takes.
    try run.setUp(4, .{}, 32, 1, simSettings(20));
    try run.drive(2_000);
    const counts = run.server.counts;
    run.tearDown();
    try testing.expect(counts.waits_dropped > 0);
    try testing.expect(counts.deadlines_writing >= counts.waits_dropped);
    // Every one that was answered got whole answers; drive checked every entry released.
    try testing.expect(counts.responses > 0 and counts.responses < counts.accepts * (client_answered + 1));
}

test "server: faults, silent clients and failing drops: every path is taken, and a seed replays exactly" {
    const faults: Faults = .{ .percent = 1, .stick_percent = 1, .drop_fail_percent = 50 };
    var backpressure: u64 = 0;
    var seed: u64 = 1;
    while (seed <= 3) : (seed += 1) {
        var runs: [2]Counts = undefined;
        for (&runs) |*counts| {
            const run = &sim_runs[0];
            try run.setUp(seed, faults, 32, 4, simSettings(100));
            try run.drive(6_000);
            counts.* = run.server.counts;
            run.tearDown();
        }
        const first = runs[0];
        try testing.expectEqualDeep(first, runs[1]);
        // A seed that reaches none of these paths tests too little.
        try testing.expect(first.deadlines_reading > 0 and first.drops > 0 and first.exhausted > 0);
        try testing.expect(first.cancels > 0 and first.retries > 0 and first.responses > 0);
        try testing.expect(first.trace != fnv_offset);
        backpressure += first.accept_backpressure;
    }
    // Some accept came back with Backpressure, and the loop waited it out (drive checks
    // the I/O type refused none as too soon).
    try testing.expect(backpressure > 0);
}

test "server: a slow send that comes back on the tick after its drops run out gets no cancel" {
    // Every drop fails and the write deadline is one tick, so a response's send is dropped
    // on each tick until its drops run out, while it completes on its own drawn tick. When
    // it comes back on the tick after the drops ran out, before that tick's pass, nothing
    // is left to cancel: the pass gives the machine no drop_exhausted, and drained follows.
    // submitCancel asserts that a cancel goes only with something to reach.
    var settled: u64 = 0;
    var cancels: u64 = 0;
    var seed: u64 = 1;
    while (seed <= 4) : (seed += 1) {
        const run = &sim_runs[0];
        try run.setUp(seed, .{ .drop_fail_percent = 100 }, 16, 4, simSettings(1));
        try run.drive(400);
        const counts = run.server.counts;
        run.tearDown();
        // No cancel was refused for room here, so none was given up.
        try testing.expectEqual(@as(u64, 0), counts.cancels_given_up);
        settled += counts.exhausted_settled;
        cancels += counts.cancels;
    }
    // Both sides of the race came up: sends that came back first, and ones still out.
    try testing.expect(settled > 0);
    try testing.expect(cancels > 0);
}

test "server: a refused cancel whose send comes back first is given up, never sent" {
    // As above, but each cancel the machine would ask for is turned into one the I/O type
    // refused for room, as a full cancel share would: the loop must send it again on a
    // later tick while its send is out, and give it up once the send came back.
    var given_up: u64 = 0;
    var cancels: u64 = 0;
    var seed: u64 = 1;
    while (seed <= 4) : (seed += 1) {
        const run = &sim_runs[0];
        try run.setUp(seed, .{ .drop_fail_percent = 100 }, 16, 4, simSettings(1));
        var tick: u32 = 0;
        while (tick < 400) : (tick += 1) {
            run.step();
            refuseDueCancels(&run.server);
        }
        run.server.stopAccepting();
        try run.finish(tick);
        const counts = run.server.counts;
        run.tearDown();
        given_up += counts.cancels_given_up;
        cancels += counts.cancels;
    }
    try testing.expect(given_up > 0);
    try testing.expect(cancels > 0); // And some went again while their send was out.
}

/// Turns each drop_exhausted the next pass would hand the machine into a cancel the I/O
/// type refused on this tick, as `submitted` records one. At most one step per entry.
fn refuseDueCancels(server: *Server(Sim)) void {
    var refused: u32 = 0;
    for (server.conns) |*maybe| {
        const conn = if (maybe.*) |*conn| conn else continue;
        if (!conn.exhausted) continue;
        assert(conn.retry == null and conn.cancel == null);
        conn.exhausted = false;
        conn.retry = .cancel;
        conn.retry_tick = server.ticks;
        refused += 1;
    }
    assert(refused <= server.conns.len);
}

/// Deadlines in ticks for the timing test, each different, so a deadline that took
/// another's value closes on the wrong tick.
const timing_idle_ticks: u32 = 900;
const timing_read_ticks: u32 = 600;
const timing_write_ticks: u32 = 70;

/// What each client sends in the timing test: a GET, answered and kept alive, then a POST
/// whose body is far longer than the read deadline lets arrive (about a byte a tick), so
/// reading ends only at the deadline.
const slow_body_filler: [3_000]u8 = @splat('a');
const request_slow_body = request_get ++ "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3000\r\n\r\n" ++
    slow_body_filler;

comptime {
    assert(request_slow_body.len < constants.http_request_size_max);
    // The GET's head arrives within the read deadline even at the slowest drawn delay;
    // the POST's body can't, even at a byte a tick.
    assert(request_get.len * (constants.sim_completion_delay_ticks_max + 1) < timing_read_ticks);
    assert(slow_body_filler.len > 2 * timing_read_ticks);
}

/// What a test sees of the loop between ticks, one record per table entry, for the rules
/// a run's totals can't show: when each deadline fires, when a refused submission goes
/// again, and the order buffers go to waiters.
const Watch = struct {
    const entries_max: u32 = 64;

    entries: [entries_max]Seen = @splat(.{}),
    /// Connections closed at each deadline: idle after an accept, idle after an answer,
    /// reading (the head, or the body), and writing.
    closes_idle_new: u32 = 0,
    closes_idle_kept: u32 = 0,
    closes_reading_head: u32 = 0,
    closes_reading_body: u32 = 0,
    closes_writing: u32 = 0,
    /// Retries the loop had counted by the last step, and the fresh ones seen pending:
    /// all of them, and those of sends.
    retries: u64 = 0,
    retries_seen: u64 = 0,
    send_retries_seen: u64 = 0,
    /// The waiting queue at the last step, oldest first, by peer.
    queue: [entries_max]io.PeerId = undefined,
    queue_len: u32 = 0,
    /// Buffers handed out; ones handed out while an earlier waiter still waited (must stay
    /// 0); and waiters whose order changed while they waited (must stay 0).
    grants: u32 = 0,
    jumps: u32 = 0,
    reorders: u32 = 0,

    const Phase = enum { none, idle, reading, writing };

    const Seen = struct {
        live: bool = false,
        peer: io.PeerId = 0,
        /// The phase the connection was last seen in, and the step it began.
        phase: Phase = .none,
        since: u32 = 0,
        /// It was answered once (its idle phase is a kept-alive one), and it read a body.
        answered: bool = false,
        body: bool = false,
        closed: bool = false,
        /// The step it was first seen waiting for a buffer, and whether it held one.
        asked_at: ?u32 = null,
        holds_buffer: bool = false,
    };

    /// The record for `index`, started afresh when a new connection holds the entry.
    fn seen(watch: *Watch, server: *const Server(Sim), index: u32) ?*Seen {
        assert(index < entries_max and index < server.conns.len);
        const record = &watch.entries[index];
        const conn = server.conns[index] orelse {
            record.* = .{};
            return null;
        };
        if (!record.live or record.peer != conn.peer) record.* = .{ .live = true, .peer = conn.peer };
        // A live connection's peer names its entry.
        assert(@as(connections.IdParts, @bitCast(record.peer)).index == index);
        return record;
    }

    /// After a step: a connection that closes was closed by the deadline of the phase it
    /// was in, exactly that many ticks after the phase began: idle from its accept or its
    /// last answer, reading from the head's first byte (never moved by later bytes, of the
    /// head or the body), writing from the request's last byte.
    fn checkDeadlines(watch: *Watch, run: *SimRun) anyerror!void {
        const step = run.sim.ticks;
        assert(step == run.server.ticks);
        var index: u32 = 0;
        while (index < run.server.conns.len) : (index += 1) {
            const record = watch.seen(&run.server, index) orelse continue;
            if (record.closed) continue;
            const phase: Phase = switch (run.table.get(record.peer).state) {
                .free => unreachable, // A live entry is never free.
                .idle => .idle,
                .reading_head, .reading_body => .reading,
                .writing => .writing,
                .closing => {
                    record.closed = true;
                    try watch.closed(record, step);
                    continue;
                },
            };
            if (run.table.get(record.peer).state == .reading_body) record.body = true;
            if (phase == .idle and record.phase == .writing) record.answered = true;
            if (phase != record.phase) {
                record.phase = phase;
                record.since = step;
            }
        }
        assert(index == run.server.conns.len);
    }

    /// Checks and counts one close seen at `step`: only a deadline closes in this run.
    fn closed(watch: *Watch, record: *const Seen, step: u32) !void {
        assert(record.closed and step >= record.since);
        const ticks: u32 = switch (record.phase) {
            .none => return error.TestUnexpectedResult, // Closed before it was seen.
            .idle => timing_idle_ticks,
            .reading => timing_read_ticks,
            .writing => timing_write_ticks,
        };
        try testing.expectEqual(ticks, step - record.since);
        switch (record.phase) {
            .none => unreachable,
            .idle => if (record.answered) {
                watch.closes_idle_kept += 1;
            } else {
                watch.closes_idle_new += 1;
            },
            .reading => if (record.body) {
                watch.closes_reading_body += 1;
            } else {
                watch.closes_reading_head += 1;
            },
            .writing => watch.closes_writing += 1,
        }
    }

    /// After a step: every retry the loop counted during it is still pending, marked with
    /// this tick, so none went again on the tick it was refused; and none is older, so
    /// each went again on the very next tick. Only for runs in which no deadline fires,
    /// since a drop gives up a pending retry.
    fn checkRetries(watch: *Watch, run: *SimRun) anyerror!void {
        const server = &run.server;
        assert(server.ticks == run.sim.ticks);
        var fresh: u64 = 0;
        for (server.conns) |maybe| {
            const conn = maybe orelse continue;
            const kind = conn.retry orelse continue;
            try testing.expectEqual(server.ticks, conn.retry_tick);
            fresh += 1;
            if (kind == .send) watch.send_retries_seen += 1;
        }
        assert(server.counts.retries >= watch.retries);
        try testing.expectEqual(server.counts.retries - watch.retries, fresh);
        watch.retries = server.counts.retries;
        watch.retries_seen += fresh;
    }

    /// After a step: buffers went to waiters in the order they asked. Waiters still waiting
    /// keep their order at the front of the queue; none took a buffer while one that asked
    /// before it still waits; and one that took a buffer without being seen waiting asked
    /// on this step, after every waiter seen before.
    fn checkQueue(watch: *Watch, run: *SimRun) anyerror!void {
        const step = run.sim.ticks;
        assert(step == run.server.ticks);
        var earliest_waiting: u32 = std.math.maxInt(u32);
        var index: u32 = 0;
        while (index < run.server.conns.len) : (index += 1) {
            const record = watch.seen(&run.server, index) orelse continue;
            if (run.server.conns[index].?.waiting == null) continue;
            if (record.asked_at == null) record.asked_at = step;
            earliest_waiting = @min(earliest_waiting, record.asked_at.?);
        }
        index = 0;
        while (index < run.server.conns.len) : (index += 1) {
            const record = watch.seen(&run.server, index) orelse continue;
            const holds = run.server.conns[index].?.response != null;
            if (holds and !record.holds_buffer) {
                const asked = record.asked_at orelse step;
                if (asked > earliest_waiting) watch.jumps += 1;
                watch.grants += 1;
                record.asked_at = null;
            }
            record.holds_buffer = holds;
        }
        watch.checkQueueOrder(&run.server);
    }

    /// The waiters left from the last step stand first in the queue, in the order they
    /// stood, and each that left it before one of them took no buffer out of turn.
    fn checkQueueOrder(watch: *Watch, server: *const Server(Sim)) void {
        assert(server.waiters_count <= entries_max);
        var now: [entries_max]io.PeerId = undefined;
        var position: u32 = 0;
        while (position < server.waiters_count) : (position += 1) {
            const index = server.waiters[(server.waiters_head + position) % server.waitersLen()];
            now[position] = server.conns[index].?.peer;
        }
        // The last step's waiters still waiting, in their old order, against the front of
        // the queue now; and none left with a buffer while one ahead of it still waits.
        var kept: u32 = 0;
        var old: u32 = 0;
        while (old < watch.queue_len) : (old += 1) {
            const peer = watch.queue[old];
            if (std.mem.findScalar(io.PeerId, now[0..server.waiters_count], peer) == null) {
                const index: u32 = @as(connections.IdParts, @bitCast(peer)).index;
                const conn = if (server.conns[index]) |*conn| conn else continue;
                if (kept > 0 and conn.peer == peer and conn.response != null) watch.jumps += 1;
                continue;
            }
            if (kept >= server.waiters_count or now[kept] != peer) watch.reorders += 1;
            kept += 1;
        }
        assert(kept <= server.waiters_count);
        @memcpy(watch.queue[0..server.waiters_count], now[0..server.waiters_count]);
        watch.queue_len = server.waiters_count;
    }
};

/// Steps `run` for `accepting` ticks, then without accepting until nothing is left, calling
/// `check` on the watch after every step, as `SimRun.drive` and `SimRun.finish` do.
fn driveWatched(run: *SimRun, watch: *Watch, accepting: u32, comptime check: fn (*Watch, *SimRun) anyerror!void) !void {
    assert(accepting < constants.sim_ticks_max);
    assert(run.server.conns.len <= Watch.entries_max);
    var tick: u32 = 0;
    while (tick < accepting) : (tick += 1) {
        run.step();
        try check(watch, run);
    }
    run.server.stopAccepting();
    while (!run.server.finished() or run.sim.in_flight > 0) : (tick += 1) {
        if (tick == constants.sim_ticks_max - 1) return error.TestUnexpectedResult;
        run.step();
        try check(watch, run);
    }
    try run.finish(tick);
    assert(tick < constants.sim_ticks_max);
}

test "server: each deadline closes its phase exactly on time: idle, kept-alive idle, head, body and write" {
    const run = &sim_runs[0];
    var watch: Watch = .{};
    const settings: Settings = .{
        .idle_ns = timing_idle_ticks * constants.tick_ns,
        .read_ns = timing_read_ticks * constants.tick_ns,
        .write_ns = timing_write_ticks * constants.tick_ns,
    };
    // A few receives and sends stick, as on clients gone silent: a connection stalls idle,
    // part way through a head, while its answer goes out, or idle after it; and the POST's
    // body is too long to finish before the read deadline. Sticking is kept low so most
    // GETs are answered, and the run long, so every phase stalls many times.
    try run.setUpStream(5, .{ .stick_percent = 3 }, request_slow_body, 48, 4, settings);
    try driveWatched(run, &watch, 20_000, Watch.checkDeadlines);
    const counts = run.server.counts;
    run.tearDown();
    // Every phase met its deadline, and only deadlines closed connections.
    try testing.expect(watch.closes_idle_new > 10 and watch.closes_idle_kept > 10);
    try testing.expect(watch.closes_reading_head > 10 and watch.closes_reading_body > 10);
    try testing.expect(watch.closes_writing > 5);
    const closes = watch.closes_idle_new + watch.closes_idle_kept + watch.closes_reading_head +
        watch.closes_reading_body + watch.closes_writing;
    try testing.expectEqual(counts.accepts, closes);
    try testing.expectEqual(counts.accepts, counts.deadlines_reading + counts.deadlines_writing);
}

test "server: a submission refused or handed back goes again on the next tick, never the same one" {
    const run = &sim_runs[0];
    // Faults hand receives and sends back with Backpressure, part way through polls. The
    // deadlines are far past the run, so no drop gives a retry up.
    var watch: Watch = .{};
    const far: Settings = .{
        .idle_ns = 20_000 * constants.tick_ns,
        .read_ns = 20_000 * constants.tick_ns,
        .write_ns = 20_000 * constants.tick_ns,
    };
    try run.setUp(9, .{ .percent = 3 }, 32, 4, far);
    try driveWatched(run, &watch, 3_000, Watch.checkRetries);
    const counts = run.server.counts;
    run.tearDown();
    try testing.expect(watch.retries_seen > 20 and watch.send_retries_seen > 0);
    try testing.expectEqual(counts.retries, watch.retries_seen);
    try testing.expectEqual(@as(u64, 0), counts.deadlines_reading + counts.deadlines_writing + counts.deadlines_closing);
}

test "server: buffers go to waiting connections in the order they asked, and no new reply jumps the queue" {
    const run = &sim_runs[0];
    var watch: Watch = .{};
    // One buffer for 32 connections: most replies wait, and a buffer comes back part way
    // through a tick's polls, while later completions may finish another request.
    try run.setUp(2, .{}, 32, 1, simSettings(2_000));
    try driveWatched(run, &watch, 2_000, Watch.checkQueue);
    const counts = run.server.counts;
    run.tearDown();
    try testing.expectEqual(@as(u32, 0), watch.jumps + watch.reorders);
    try testing.expect(counts.buffer_waits > 100);
    try testing.expectEqual(counts.responses, watch.grants);
}

test "server: waiters dropped from the middle of the queue leave the others in order" {
    const run = &sim_runs[0];
    var watch: Watch = .{};
    // Two buffers, and a write deadline shorter than the queue takes: waiters are dropped
    // from anywhere in it, and two buffers may come free in one tick.
    try run.setUp(4, .{}, 32, 2, simSettings(20));
    try driveWatched(run, &watch, 2_000, Watch.checkQueue);
    const counts = run.server.counts;
    run.tearDown();
    try testing.expectEqual(@as(u32, 0), watch.jumps + watch.reorders);
    try testing.expect(counts.waits_dropped > 0 and counts.buffer_waits > counts.waits_dropped);
    try testing.expect(watch.grants >= counts.responses);
}

/// Ticks a test over a real socket may take. Reason: each tick that finds nothing waits a
/// millisecond, so this is seconds, far past what a local socket needs.
const real_ticks_max: u32 = 5_000;

/// The real I/O type and its ring, in static memory: it holds a slot for every operation
/// the ring can.
var real_io: io.real.Real = undefined;

/// A test over a real Unix socket: a private directory under /tmp, the listener in it, a
/// table, the real I/O type and the loop.
const RealRun = struct {
    dir: [48:0]u8,
    path: [64:0]u8,
    startup: StartupAllocator,
    gpa: std.mem.Allocator,
    table: Table,
    listener: io.listener.Listener,
    server: Server(io.real.Real),
    /// What the client has read so far, and how much `readDone` waits for: that many
    /// bytes, or end of stream when 0.
    reading: Reading,
    want: u32,

    const capacity: u32 = 4;

    fn setUp(run: *RealRun) !void {
        return run.setUpFor(linux.geteuid());
    }

    /// `setUp` with `proxy_user` as the only user whose connections are accepted; the
    /// test's own clients are refused unless it is the test's user.
    fn setUpFor(run: *RealRun, proxy_user: u32) !void {
        comptime assert("/tmp/cc-server-ffffffffffffffff/s".len < @typeInfo(@TypeOf(run.path)).array.len);
        var random: [8]u8 = undefined;
        try testing.expectEqual(random.len, linux.getrandom(&random, random.len, 0));
        const tag = std.mem.readInt(u64, &random, .little);
        _ = try std.fmt.bufPrintSentinel(&run.dir, "/tmp/cc-server-{x}", .{tag}, 0);
        _ = try std.fmt.bufPrintSentinel(&run.path, "/tmp/cc-server-{x}/s", .{tag}, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdir(&run.dir, 0o700)));
        errdefer run.removeDir();
        const per_connection: u64 = connections.entry_bytes + @sizeOf(?Conn) + request_size + @sizeOf(u16);
        const budget = per_connection * capacity + response_size + @sizeOf(u16);
        run.startup = .init(testing.allocator, budget);
        run.gpa = run.startup.allocator();
        run.table = try Table.init(run.gpa, capacity);
        errdefer run.table.deinit(run.gpa);
        run.listener = try io.listener.open(std.mem.sliceTo(&run.path, 0));
        errdefer run.listener.close();
        real_io = try io.real.Real.init(&run.startup, &run.table, proxy_user);
        errdefer real_io.deinit();
        run.server = try .init(&run.startup, &real_io, &run.table, run.listener.socket, 1, .{});
        // Exactly the bytes counted, the ring's own memory being the kernel's: nothing hidden.
        try testing.expectEqual(budget, run.startup.bytes_live);
        run.startup.finishStartup();
        assert(run.table.count() == 0);
    }

    /// Ticks until `done` holds, waiting a millisecond after a tick that found nothing.
    fn tickUntil(run: *RealRun, comptime done: fn (*RealRun, linux.fd_t) bool, client: linux.fd_t) !void {
        assert(client >= -1);
        var ticks: u32 = 0;
        while (!done(run, client)) : (ticks += 1) {
            if (ticks == real_ticks_max) return error.TestUnexpectedResult;
            if (run.server.tick() == 0) {
                const pause: linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
                _ = linux.nanosleep(&pause, null);
            }
            run.server.checkInvariants();
        }
        assert(ticks <= real_ticks_max);
    }

    /// Stops accepting, then serves one more client that connects and closes at once, so
    /// the accept in flight completes, and ticks until nothing is left.
    fn finish(run: *RealRun) !void {
        assert(run.server.accepting);
        assert(run.server.accept != null); // The loop keeps one in flight.
        run.server.stopAccepting();
        const last = try run.connect();
        _ = linux.close(last);
        try run.tickUntil(finishedDone, -1);
        try testing.expectEqual(run.server.counts.accepts, real_io.released);
    }

    fn finishedDone(run: *RealRun, client: linux.fd_t) bool {
        assert(client == -1);
        assert(!run.server.accepting);
        return run.server.finished();
    }

    /// A client socket connected to the listener: the kernel completes it from the
    /// listener's backlog, before anything accepts it.
    fn connect(run: *RealRun) !linux.fd_t {
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const client: linux.fd_t = @intCast(rc);
        assert(client > linux.STDERR_FILENO);
        errdefer _ = linux.close(client);
        var address: linux.sockaddr.un = .{ .path = @splat(0) };
        const path = std.mem.sliceTo(&run.path, 0);
        @memcpy(address.path[0..path.len], path);
        assert(path.len < address.path.len and address.path[path.len] == 0);
        const connected = linux.connect(client, @ptrCast(&address), @sizeOf(linux.sockaddr.un));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(connected));
        return client;
    }

    fn tearDown(run: *RealRun) void {
        assert(run.table.count() == 0);
        real_io.deinit();
        run.listener.close();
        run.startup.beginShutdown();
        run.server.deinit(run.gpa);
        run.table.deinit(run.gpa);
        assert(run.startup.bytes_live == 0);
        run.removeDir();
    }

    /// Removes the lock file the listener leaves beside its socket, then the directory.
    fn removeDir(run: *RealRun) void {
        var lock: [72:0]u8 = undefined;
        // The longest path and the suffix fit the buffer.
        comptime assert(@typeInfo(@FieldType(RealRun, "path")).array.len + ".lock".len + 1 <= lock.len);
        assert(std.mem.sliceTo(&run.path, 0).len + ".lock".len < lock.len);
        const lock_path = std.fmt.bufPrintSentinel(&lock, "{s}.lock", .{std.mem.sliceTo(&run.path, 0)}, 0) catch unreachable;
        assert(std.mem.endsWith(u8, lock_path, ".lock"));
        // The directory is this test's own, 0700 from its mkdir, so the lock in it is ours.
        _ = linux.unlink(lock_path);
        if (linux.errno(linux.rmdir(&run.dir)) != .SUCCESS) std.log.warn("test dir {s}: rmdir failed", .{&run.dir});
    }
};

/// Writes all of `bytes` to a blocking client socket.
fn clientWrite(client: linux.fd_t, bytes: []const u8) !void {
    assert(bytes.len > 0);
    assert(client > linux.STDERR_FILENO);
    const written = linux.write(client, bytes.ptr, bytes.len);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(written));
    // A local socket's buffer takes a short request whole.
    try testing.expectEqual(bytes.len, written);
}

/// What a client has read so far, and whether it has read end of stream.
const Reading = struct {
    bytes: [4096]u8 = undefined,
    len: u32 = 0,
    ended: bool = false,
};

/// Reads what has arrived, without waiting, and says whether the client holds the bytes
/// `run.want` names, or end of stream when it wants none.
fn readDone(run: *RealRun, client: linux.fd_t) bool {
    assert(client >= 0);
    // Room left, so a read of 0 means end of stream, never a full buffer.
    assert(run.reading.len < run.reading.bytes.len);
    const room = run.reading.bytes[run.reading.len..];
    const rc = linux.recvfrom(client, room.ptr, room.len, linux.MSG.DONTWAIT, null, null);
    if (linux.errno(rc) == .SUCCESS) {
        if (rc == 0) run.reading.ended = true;
        run.reading.len += @intCast(rc);
    }
    return if (run.want == 0) run.reading.ended else run.reading.len >= run.want;
}

/// Clears what the client has read and sets what `readDone` waits for.
fn expectRead(run: *RealRun, want: usize) void {
    assert(want <= run.reading.bytes.len);
    // Room left past what is wanted, and nothing wanted shorter than a status line.
    assert(want < run.reading.bytes.len);
    assert(want == 0 or want >= "HTTP/1.1 200 OK\r\n".len);
    run.reading = .{};
    run.want = @intCast(want);
}

/// The response the router gives `text`, written with or without Connection: close.
fn expectedResponse(text: []const u8, close: bool, buffer: []u8) ![]const u8 {
    assert(text.len > 0);
    assert(buffer.len > 0);
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse(text, &scan);
    var response = router.route(&request);
    response.close = close;
    const len = try http_response.write(buffer, response);
    return buffer[0..len];
}

test "server: over a real Unix socket, a client gets the page, then a HEAD that closes" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var run: RealRun = undefined;
    try run.setUp();
    const client = try run.connect();
    defer _ = linux.close(client);
    var expected_bytes: [2048]u8 = undefined;

    // A kept-alive GET gets the page, byte for byte, and the connection stays open.
    try clientWrite(client, request_get);
    const page = try expectedResponse(request_get, false, &expected_bytes);
    expectRead(&run, page.len);
    try run.tickUntil(readDone, client);
    try testing.expectEqualStrings(page, run.reading.bytes[0..run.reading.len]);
    try testing.expect(!run.reading.ended);

    // A HEAD asking to close gets the page's head with Connection: close, then end of stream.
    const head_close = "HEAD / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n";
    try clientWrite(client, head_close);
    const head = try expectedResponse(head_close, true, &expected_bytes);
    expectRead(&run, 0);
    try run.tickUntil(readDone, client);
    try testing.expectEqualStrings(head, run.reading.bytes[0..run.reading.len]);
    try testing.expect(std.mem.find(u8, head, "Connection: close\r\n") != null);
    try testing.expectEqual(@as(u64, 2), run.server.counts.responses);
    try run.finish();
    try testing.expectEqual(@as(u64, 2), run.server.counts.accepts);
    run.tearDown();
}

test "server: over a real Unix socket, a listed X-Real-IP is the peer's and one address is the client's, both answered" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var run: RealRun = undefined;
    try run.setUp();
    const client = try run.connect();
    defer _ = linux.close(client);
    var expected_bytes: [2048]u8 = undefined;

    // A list, as a client might append to nginx's address: answered as the proxy's own.
    const listed = "GET / HTTP/1.1\r\nHost: a\r\nX-Real-IP: 192.0.2.1, 198.51.100.2\r\n\r\n";
    try clientWrite(client, listed);
    const page = try expectedResponse(listed, false, &expected_bytes);
    expectRead(&run, page.len);
    try run.tickUntil(readDone, client);
    try testing.expectEqualStrings(page, run.reading.bytes[0..run.reading.len]);
    try testing.expectEqual(@as(u64, 1), run.server.counts.client_list);
    try testing.expectEqual(@as(u64, 0), run.server.counts.client_addresses);
    try testing.expectEqual(@as(u64, 1), run.server.fallback_log.lines);

    // An empty field moments later is counted, and summed for a later line, not logged.
    const empty = "GET / HTTP/1.1\r\nHost: a\r\nX-Real-IP:\r\n\r\n";
    try clientWrite(client, empty);
    expectRead(&run, page.len);
    try run.tickUntil(readDone, client);
    try testing.expectEqualStrings(page, run.reading.bytes[0..run.reading.len]);
    try testing.expectEqual(@as(u64, 1), run.server.counts.client_empty);
    try testing.expectEqual(@as(u64, 1), run.server.fallback_log.lines);

    // One address on the same connection names the client; the request closes.
    const single = "GET / HTTP/1.1\r\nHost: a\r\nX-Real-IP: 2001:db8::2\r\nConnection: close\r\n\r\n";
    try clientWrite(client, single);
    const closing = try expectedResponse(single, true, &expected_bytes);
    expectRead(&run, 0);
    try run.tickUntil(readDone, client);
    try testing.expectEqualStrings(closing, run.reading.bytes[0..run.reading.len]);
    try testing.expectEqual(@as(u64, 1), run.server.counts.client_addresses);
    try testing.expectEqual(@as(u64, 2), run.server.fallback_log.fallbacks);
    try run.finish();
    run.tearDown();
}

test "server: over a real Unix socket, a client that isn't the proxy is closed unanswered and the loop keeps accepting" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var run: RealRun = undefined;
    // The test's own user is the stranger: the proxy's is set to someone else.
    const user = linux.geteuid();
    try run.setUpFor(if (user == 0) 1 else user - 1);
    const client = try run.connect();
    defer _ = linux.close(client);
    // The connection closes with no byte back. (Nothing is sent first: a Unix socket
    // closed with unread bytes resets its peer, which would hide the end of stream.)
    expectRead(&run, 0);
    try run.tickUntil(readDone, client);
    try testing.expectEqual(@as(u32, 0), run.reading.len);
    try testing.expect(run.reading.ended);
    try testing.expectEqual(@as(u64, 1), run.server.counts.accept_refused_peers);
    try testing.expectEqual(@as(u64, 0), run.server.counts.accepts + run.server.counts.requests);
    try testing.expectEqual(user, real_io.peer_check.refused_last);
    // The loop accepts again at once: a second stranger is refused the same way.
    const second = try run.connect();
    defer _ = linux.close(second);
    expectRead(&run, 0);
    try run.tickUntil(readDone, second);
    try testing.expectEqual(@as(u64, 2), run.server.counts.accept_refused_peers);
    // `finish` connects once more to end the accept in flight; that one is refused too.
    try run.finish();
    try testing.expectEqual(@as(u64, 3), run.server.counts.accept_refused_peers);
    try testing.expectEqual(@as(u32, 0), run.table.count());
    run.tearDown();
}

test "server: over a real Unix socket, a refused head gets its status and the connection closes" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var run: RealRun = undefined;
    try run.setUp();
    const client = try run.connect();
    defer _ = linux.close(client);
    try clientWrite(client, "GET / HTTP/1.1\r\n\r\n"); // HTTP/1.1 without a Host field.
    expectRead(&run, 0);
    try run.tickUntil(readDone, client);
    const refusal = "HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
    try testing.expectEqualStrings(refusal, run.reading.bytes[0..run.reading.len]);
    try testing.expectEqual(@as(u64, 1), run.server.counts.refusals);
    try run.finish();
    run.tearDown();
}

test "server: over a real Unix socket, pipelined bytes and HTTP/1.0 each close after one answer" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var run: RealRun = undefined;
    try run.setUp();
    var expected_bytes: [2048]u8 = undefined;
    const texts = [_][]const u8{
        // A second request behind the first: no pipelining, so only the first is answered.
        request_get ++ request_get,
        // HTTP/1.0 closes by default.
        "GET / HTTP/1.0\r\n\r\n",
    };
    for (texts) |text| {
        const client = try run.connect();
        defer _ = linux.close(client);
        try clientWrite(client, text);
        expectRead(&run, 0);
        try run.tickUntil(readDone, client);
        const first = try expectedResponse(text, true, &expected_bytes);
        try testing.expectEqualStrings(first, run.reading.bytes[0..run.reading.len]);
    }
    try testing.expectEqual(@as(u64, texts.len), run.server.counts.responses);
    try run.finish();
    run.tearDown();
}

/// Reads whatever has arrived on `client` without waiting; true at end of stream.
fn clientEnded(client: linux.fd_t) bool {
    assert(client > linux.STDERR_FILENO);
    var bytes: [64]u8 = undefined;
    const rc = linux.recvfrom(client, &bytes, bytes.len, linux.MSG.DONTWAIT, null, null);
    return linux.errno(rc) == .SUCCESS and rc == 0;
}

/// The clients the table-fill test connects: one more than the table holds.
const fill_clients: u32 = RealRun.capacity + 1;

fn tableFilled(run: *RealRun, client: linux.fd_t) bool {
    assert(client == -1);
    assert(run.table.count() <= RealRun.capacity);
    return run.server.counts.accepts == RealRun.capacity and real_io.refused == 1;
}

test "server: over a real Unix socket, a full table holds exactly its connections and closes the next" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var run: RealRun = undefined;
    try run.setUp();
    var clients: [fill_clients]linux.fd_t = @splat(-1);
    defer for (clients) |client| if (client >= 0) {
        _ = linux.close(client);
    };
    for (&clients) |*client| client.* = try run.connect();
    try run.tickUntil(tableFilled, -1);
    // The table counts exactly the connections it holds, and the one past it was closed.
    try testing.expectEqual(RealRun.capacity, run.table.count());
    try testing.expectEqual(@as(u64, 1), run.server.counts.accept_failures);
    // The backlog hands connections over in the order they came, so the one closed is the
    // last client's, and every earlier one is still open.
    for (clients, 0..) |client, index| {
        try testing.expectEqual(index == fill_clients - 1, clientEnded(client));
    }
    // Every held connection's socket is its own: the table names each once, no two alike.
    var held: u32 = 0;
    var sockets: [RealRun.capacity]io.Socket = @splat(-1);
    for (run.server.conns) |maybe| {
        const conn = maybe orelse continue;
        const socket = run.table.lookup(conn.peer).?.socket;
        try testing.expect(std.mem.findScalar(io.Socket, sockets[0..held], socket) == null);
        sockets[held] = socket;
        held += 1;
    }
    try testing.expectEqual(run.table.count(), held);
    // The clients leave; each connection ends and its entry is released.
    for (&clients) |*client| {
        _ = linux.close(client.*);
        client.* = -1;
    }
    try run.finish();
    // finish checked every accepted connection was released; the four held ones among them.
    try testing.expect(run.server.counts.releases >= RealRun.capacity);
    run.tearDown();
}

fn sendInFlight(run: *RealRun, client: linux.fd_t) bool {
    assert(client >= 0);
    assert(run.server.accepting);
    for (run.server.conns) |maybe| {
        const conn = maybe orelse continue;
        if (run.table.get(conn.peer).state == .writing) return true;
    }
    return false;
}

fn stopFinished(run: *RealRun, client: linux.fd_t) bool {
    assert(client >= 0);
    assert(run.server.stopping);
    _ = readDone(run, client);
    return run.server.finished() and run.reading.ended;
}

test "server: over a real Unix socket, a stop while a kept-alive answer is going out closes after it" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var run: RealRun = undefined;
    try run.setUp();
    const client = try run.connect();
    defer _ = linux.close(client);
    // A GET kept alive: its answer says nothing of closing.
    try clientWrite(client, request_get);
    expectRead(&run, 0);
    try run.tickUntil(sendInFlight, client);
    run.server.stop();
    // The accept in flight completes with a connection that closes at once, as the server
    // program makes one.
    const last = try run.connect();
    _ = linux.close(last);
    // The answer goes out whole, then the connection closes: well within the ticks a test
    // waits, where waiting idle would take the 75-second idle deadline.
    try run.tickUntil(stopFinished, client);
    var expected_bytes: [2048]u8 = undefined;
    const page = try expectedResponse(request_get, false, &expected_bytes);
    try testing.expectEqualStrings(page, run.reading.bytes[0..run.reading.len]);
    try testing.expectEqual(@as(u64, 1), run.server.counts.responses);
    try testing.expectEqual(run.server.counts.accepts, real_io.released);
    run.tearDown();
}

fn readingHead(run: *RealRun, client: linux.fd_t) bool {
    assert(client >= 0);
    assert(run.server.accepting);
    for (run.server.conns) |maybe| {
        const conn = maybe orelse continue;
        if (run.table.get(conn.peer).state == .reading_head) return true;
    }
    return false;
}

test "server: over a real Unix socket, a request finished after a stop gets an answer that says it closes" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var run: RealRun = undefined;
    try run.setUp();
    const client = try run.connect();
    defer _ = linux.close(client);
    // Half the head before the stop, the rest after it.
    const cut = 10;
    try clientWrite(client, request_get[0..cut]);
    expectRead(&run, 0);
    try run.tickUntil(readingHead, client);
    run.server.stop();
    const last = try run.connect();
    _ = linux.close(last);
    try clientWrite(client, request_get[cut..]);
    try run.tickUntil(stopFinished, client);
    // A kept-alive GET, answered with Connection: close, then end of stream.
    var expected_bytes: [2048]u8 = undefined;
    const page = try expectedResponse(request_get, true, &expected_bytes);
    try testing.expectEqualStrings(page, run.reading.bytes[0..run.reading.len]);
    try testing.expectEqual(@as(u64, 1), run.server.counts.responses);
    run.tearDown();
}
