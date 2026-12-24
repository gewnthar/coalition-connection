//! One outgoing HTTPS exchange over std's TLS client (roadmap core 7).
//!
//! Job:
//!   For one worker: look up an allowed host, connect within a timeout, run the TLS
//!   handshake with the server's certificate checked against the system CA bundle and the
//!   host's name, send the request's bytes, and read the reply until the server closes the
//!   connection. Every step has a timeout (socket.zig) and the whole exchange a deadline.
//!
//! Inputs:
//!   A `Request`: the host (only EVE's, by type), the request bytes and a buffer for the
//!   reply. The CA bundle, loaded once at startup by `Trust.load`.
//!
//! Outputs:
//!   The reply's length in the caller's buffer, or a named error. HTTP itself (status,
//!   headers, body) is the caller's job; this file moves bytes. The reply ends when the
//!   server closes the connection, so requests must say "Connection: close". A reply that
//!   doesn't fit the buffer is refused whole.
//!
//! Each worker owns a `Fetcher` with its own buffers and its own single-threaded
//! `std.Io.Threaded`, which std's DNS lookup and the bundle's lock need. Nothing here
//! allocates: the bundle is the one allocation, made at startup.
//!
//! A connection ending without TLS's close_notify is refused (std's default), so a reply
//! cut short by an attacker can't pass as whole.
//!
//! Limits (src/constants.zig):
//!   outgoing_connect_timeout_ms, outgoing_step_timeout_ms, outgoing_request_timeout_ms,
//!   outgoing_dns_results_max, outgoing_tls_buffer_size.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const socket = @import("socket.zig");
const hosts = @import("hosts.zig");

const tls = std.crypto.tls;
const Bundle = std.crypto.Certificate.Bundle;
const HostName = std.Io.net.HostName;
const IpAddress = std.Io.net.IpAddress;
const LookupResult = HostName.LookupResult;

pub const buffer_size = constants.outgoing_tls_buffer_size;
pub const dns_results_max = constants.outgoing_dns_results_max;

/// The TLS write buffer: one record's plaintext. std's flush encrypts the buffer into a
/// single record of at most this much and then empties it, so a larger buffer would drop
/// whatever didn't fit; longer requests go out through drain, record by record.
pub const write_buffer_size: u32 = tls.max_ciphertext_inner_record_len;

comptime {
    // std's TLS client asserts its reader holds a whole record.
    assert(buffer_size >= tls.Client.min_buffer_len);
    assert(write_buffer_size <= buffer_size);
    // Two 512-byte DNS replies of 16-byte A records, after header and question each, and
    // the canonical name: see the constant's reason.
    assert(dns_results_max >= 2 * ((512 - 12 - 5) / 16) + 1);
}

/// One exchange. `bytes` must ask the server to close the connection after its reply
/// ("Connection: close"): the reply ends only when the connection does, so a kept-alive
/// connection would hold the worker until the step timeout and fail.
pub const Request = struct {
    host: hosts.Host,
    bytes: []const u8,
    /// The reply's buffer; empty when a sink reads the reply instead.
    response: []u8,
    /// Reads the reply as it arrives, in place of `response`, until its own deadline.
    sink: ?Sink = null,

    /// What the pool and every stand-in for it check before they take a request: bytes to
    /// send, and one place for the reply, the buffer or the sink.
    pub fn check(request: *const Request) void {
        assert(request.bytes.len > 0);
        assert((request.response.len > 0) != (request.sink != null));
    }
};

/// A reader of a reply too large for any buffer (src/sde/stream.zig): handed the TLS
/// reader once the request is sent, on the worker's thread. Its errors other than a
/// timeout or a lost connection are its own to name: it returns `error.StreamFailed`.
pub const Sink = struct {
    context: *anyopaque,
    consume: *const fn (context: *anyopaque, reader: *std.Io.Reader) FetchError!u32,
    /// The monotonic time, in nanoseconds, by which the whole exchange must end.
    deadline_ns: u64,
};

pub const FetchError = error{
    /// DNS found no address for the host.
    LookupFailed,
    /// No address accepted a connection.
    ConnectFailed,
    /// A step, or the whole exchange, ran past its time.
    Timeout,
    /// The handshake failed: a certificate not issued for the host or not chained to the
    /// bundle, an alert, or a protocol error.
    HandshakeFailed,
    /// The connection failed after the handshake, or ended without close_notify.
    ConnectionFailed,
    /// The reply is longer than the caller's buffer.
    ResponseTooLarge,
    /// The pool was stopping, so the request never ran.
    Stopped,
    /// A sink refused the reply; it keeps the reason.
    StreamFailed,
    /// No socket could be made.
    SystemResources,
};

/// The CA bundle, shared by every worker, read-only after startup.
pub const Trust = struct {
    bundle: Bundle = .empty,
    lock: std.Io.RwLock = .init,

    /// Reads the system's CA bundle. Startup only: `gpa` is the startup allocator.
    pub fn load(self: *Trust, gpa: std.mem.Allocator, io: std.Io) !void {
        assert(self.bundle.bytes.items.len == 0);
        try self.bundle.rescan(gpa, io, std.Io.Clock.real.now(io));
        if (self.bundle.map.count() == 0) return error.BundleEmpty;
        assert(self.bundle.bytes.items.len > 0);
    }

    /// Reads the CA bundle at the absolute path `path`, a PEM file of certificates, as the
    /// server does: its container has no system bundle of its own, so the deployment mounts
    /// the host's. Startup only: `gpa` is the startup allocator.
    pub fn loadFile(self: *Trust, gpa: std.mem.Allocator, io: std.Io, path: []const u8) LoadFileError!void {
        assert(self.bundle.bytes.items.len == 0);
        assert(path.len > 1 and path[0] == '/');
        try self.bundle.addCertsFromFilePathAbsolute(gpa, io, std.Io.Clock.real.now(io), path);
        if (self.bundle.map.count() == 0) return error.BundleEmpty;
        assert(self.bundle.bytes.items.len > 0);
    }
};

pub const LoadFileError = Bundle.AddCertsFromFilePathError || error{
    /// The file holds no certificate that hasn't expired.
    BundleEmpty,
};

/// How long each step may take; tests shorten them.
pub const Timeouts = struct {
    connect_ms: u32 = constants.outgoing_connect_timeout_ms,
    step_ms: u32 = constants.outgoing_step_timeout_ms,
    request_ms: u32 = constants.outgoing_request_timeout_ms,
};

/// Where a reply goes: a buffer, or a sink that reads it as it arrives.
const Reply = struct {
    buffer: []u8,
    sink: ?Sink = null,
};

pub const Fetcher = struct {
    trust: *Trust,
    timeouts: Timeouts = .{},
    threaded: std.Io.Threaded = .init_single_threaded,
    socket_read: [buffer_size]u8 = undefined,
    socket_write: [buffer_size]u8 = undefined,
    tls_read: [buffer_size]u8 = undefined,
    tls_write: [write_buffer_size]u8 = undefined,

    /// Runs one exchange with an allowed host on port 443.
    pub fn fetch(self: *Fetcher, request: Request) FetchError!u32 {
        assert(request.bytes.len > 0);
        assert((request.response.len > 0) != (request.sink != null));
        const deadline = if (request.sink) |sink|
            sink.deadline_ns
        else
            socket.nowNs() + @as(u64, self.timeouts.request_ms) * std.time.ns_per_ms;
        const name = request.host.name();
        return self.fetchFrom(name, name, 443, request.bytes, .{ .buffer = request.response, .sink = request.sink }, deadline);
    }

    /// The exchange itself. `connect_name` is what DNS looks up and `certificate_name`
    /// what the certificate must name; only tests make them differ.
    fn fetchFrom(
        self: *Fetcher,
        connect_name: []const u8,
        certificate_name: []const u8,
        port: u16,
        bytes: []const u8,
        reply: Reply,
        deadline_ns: u64,
    ) FetchError!u32 {
        assert(certificate_name.len > 0);
        assert(reply.buffer.len <= std.math.maxInt(u32));
        const response = reply.buffer;
        const fd = try self.connectAny(connect_name, port, deadline_ns);
        defer _ = std.os.linux.close(fd);
        var reader: socket.Reader = .init(fd, &self.socket_read, deadline_ns);
        var writer: socket.Writer = .init(fd, &self.socket_write, deadline_ns);
        var client = self.handshake(&reader, &writer, certificate_name) catch
            return classify(&reader, &writer, error.HandshakeFailed);
        client.writer.writeAll(bytes) catch return classify(&reader, &writer, error.ConnectionFailed);
        client.writer.flush() catch return classify(&reader, &writer, error.ConnectionFailed);
        writer.interface.flush() catch return classify(&reader, &writer, error.ConnectionFailed);
        if (reply.sink) |sink| {
            return sink.consume(sink.context, &client.reader) catch |err| switch (err) {
                error.StreamFailed => if (reader.failure == .timeout) error.Timeout else error.StreamFailed,
                else => |other| other,
            };
        }
        const length = client.reader.readSliceShort(response) catch
            return classify(&reader, &writer, error.ConnectionFailed);
        if (length == response.len) {
            // A full buffer: the reply must end here.
            if (client.reader.peekByte()) |_| return error.ResponseTooLarge else |err| switch (err) {
                error.EndOfStream => {},
                error.ReadFailed => return classify(&reader, &writer, error.ConnectionFailed),
            }
        }
        assert(length <= response.len);
        return @intCast(length);
    }

    fn handshake(self: *Fetcher, reader: *socket.Reader, writer: *socket.Writer, host: []const u8) !tls.Client {
        assert(host.len > 0);
        assert(self.trust.bundle.map.count() > 0);
        const io = self.threaded.io();
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        // From the kernel each time: io.random would fall back to the clock and the pid
        // if the kernel had none, which would make the session keys guessable.
        try io.randomSecure(&entropy);
        return tls.Client.init(&reader.interface, &writer.interface, .{
            .host = .{ .explicit = host },
            .ca = .{
                .bundle = .{
                    // Never used on Linux: std downloads no roots here (Certificate.Chain is
                    // void), so the handshake allocates nothing.
                    .gpa = std.mem.Allocator.failing,
                    .io = io,
                    .lock = &self.trust.lock,
                    .bundle = &self.trust.bundle,
                },
            },
            .write_buffer = &self.tls_write,
            .read_buffer = &self.tls_read,
            .entropy = &entropy,
            .realtime_now = std.Io.Clock.real.now(io),
        });
    }

    /// Looks the name up and tries each address in turn until one connects.
    fn connectAny(self: *Fetcher, name: []const u8, port: u16, deadline_ns: u64) FetchError!std.os.linux.fd_t {
        assert(name.len > 0);
        assert(deadline_ns > 0);
        const io = self.threaded.io();
        const host_name = HostName.init(name) catch return error.LookupFailed;
        var results: [dns_results_max]LookupResult = undefined;
        var queue: std.Io.Queue(LookupResult) = .init(&results);
        host_name.lookup(io, &queue, .{ .port = port }) catch return error.LookupFailed;
        var last: FetchError = error.LookupFailed;
        for (0..dns_results_max) |_| {
            const result = queue.getOneUncancelable(io) catch break;
            const address = switch (result) {
                .address => |address| address,
                .canonical_name => continue,
            };
            if (socket.nowNs() >= deadline_ns) return error.Timeout;
            return socket.connect(&address, self.timeouts.connect_ms, self.timeouts.step_ms) catch |err| {
                last = switch (err) {
                    error.Timeout => error.Timeout,
                    error.ConnectFailed => error.ConnectFailed,
                    error.SystemResources => error.SystemResources,
                };
                continue;
            };
        }
        return last;
    }
};

/// Names a failure: the socket's own reason first (a timeout or a reset shows through
/// std's errors as ReadFailed or WriteFailed), then `otherwise`.
fn classify(reader: *const socket.Reader, writer: *const socket.Writer, otherwise: FetchError) FetchError {
    assert(otherwise == error.HandshakeFailed or otherwise == error.ConnectionFailed);
    // Both sides of the one connection.
    assert(reader.fd == writer.fd);
    // std's own errors (a TLS decrypt failure, a truncation) carry no socket reason and
    // take `otherwise`.
    if (reader.failure == .timeout or writer.failure == .timeout) return error.Timeout;
    return otherwise;
}

// ---- Tests -------------------------------------------------------------------------------
//
// No TLS server is at hand in tests, and a recorded handshake can't be replayed: the client
// draws fresh randomness each time, so a recording's keys never match. These tests drive
// the real socket and handshake paths against local servers that fail in each way; a
// successful exchange with EVE's hosts is checked by hand.

const testing = std.testing;
const linux = std.os.linux;

const Listener = struct {
    fd: linux.fd_t,
    port: u16,

    fn open() !Listener {
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const fd: linux.fd_t = @intCast(rc);
        var address: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        var length: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(fd, @ptrCast(&address), length)));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(fd, 4)));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(fd, @ptrCast(&address), &length)));
        return .{ .fd = fd, .port = std.mem.bigToNative(u16, address.port) };
    }

    fn close(self: Listener) void {
        _ = linux.close(self.fd);
    }
};

/// Accepts one connection, sends `reply` a byte every `gap_ms`, then closes.
fn serve(listener: Listener, reply: []const u8, gap_ms: u32) void {
    // Gives up after two seconds, so a test whose fetch never connects fails instead of
    // hanging on the join.
    var fds = [_]linux.pollfd{.{ .fd = listener.fd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&fds, 1, 2_000) != 1) return;
    const rc = linux.accept4(listener.fd, null, null, linux.SOCK.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    for (reply) |byte| {
        if (gap_ms > 0) {
            const pause: linux.timespec = .{ .sec = 0, .nsec = @as(isize, gap_ms) * std.time.ns_per_ms };
            _ = linux.nanosleep(&pause, null);
        }
        if (linux.errno(linux.sendto(fd, &[1]u8{byte}, 1, linux.MSG.NOSIGNAL, null, 0)) != .SUCCESS) return;
    }
}

const TestFetch = struct {
    trust: Trust = .{},
    fetcher: Fetcher = undefined,
    response: [64]u8 = undefined,

    fn create(timeouts: Timeouts) !*TestFetch {
        const self = try testing.allocator.create(TestFetch);
        self.* = .{};
        try self.trust.load(testing.allocator, std.Io.Threaded.global_single_threaded.io());
        self.fetcher = .{ .trust = &self.trust, .timeouts = timeouts };
        return self;
    }

    fn destroy(self: *TestFetch) void {
        self.trust.bundle.deinit(testing.allocator);
        testing.allocator.destroy(self);
    }

    fn run(self: *TestFetch, name: []const u8, port: u16) FetchError!u32 {
        const deadline = socket.nowNs() + @as(u64, self.fetcher.timeouts.request_ms) * std.time.ns_per_ms;
        return self.fetcher.fetchFrom(name, "login.eveonline.com", port, "GET / HTTP/1.1\r\n\r\n", .{ .buffer = &self.response }, deadline);
    }
};

const short: Timeouts = .{ .connect_ms = 1_000, .step_ms = 200, .request_ms = 2_000 };

test "tls: the system CA bundle loads" {
    const fetch = try TestFetch.create(.{});
    defer fetch.destroy();
    try testing.expect(fetch.trust.bundle.map.count() > 0);
}

test "tls: loadFile reads a PEM bundle by path, and refuses a missing or empty one" {
    const io = std.Io.Threaded.global_single_threaded.io();
    // Debian's and RHEL's paths for the system bundle; the build machines have one.
    const paths = [_][]const u8{ "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt" };
    var loaded = false;
    for (paths) |path| {
        var trust: Trust = .{};
        trust.loadFile(testing.allocator, io, path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer trust.bundle.deinit(testing.allocator);
        try testing.expect(trust.bundle.map.count() > 0);
        loaded = true;
    }
    try testing.expect(loaded);
    var missing: Trust = .{};
    try testing.expectError(error.FileNotFound, missing.loadFile(testing.allocator, io, "/nonexistent/ca-bundle.crt"));
    // An empty regular file holds no certificate.
    var random: [8]u8 = undefined;
    try testing.expectEqual(random.len, linux.getrandom(&random, random.len, 0));
    var name: [48:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&name, "/tmp/tls-empty-{x}", .{&random}, 0);
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    _ = linux.close(@intCast(rc));
    defer _ = linux.unlink(path);
    var empty: Trust = .{};
    try testing.expectError(error.BundleEmpty, empty.loadFile(testing.allocator, io, path));
    empty.bundle.deinit(testing.allocator);
}

test "tls: a name that isn't a host name is refused before any lookup" {
    const fetch = try TestFetch.create(short);
    defer fetch.destroy();
    try testing.expectError(error.LookupFailed, fetch.run("bad name", 443));
}

test "tls: a refused connection is named" {
    const fetch = try TestFetch.create(short);
    defer fetch.destroy();
    const listener: Listener = try .open();
    // Closed before anyone connects: the port now refuses.
    listener.close();
    try testing.expectError(error.ConnectFailed, fetch.run("127.0.0.1", listener.port));
}

test "tls: a server that never answers the handshake times out at the step timeout" {
    const fetch = try TestFetch.create(short);
    defer fetch.destroy();
    const listener: Listener = try .open();
    defer listener.close();
    const started = socket.nowNs();
    // The kernel completes the connect; nothing ever reads or replies.
    try testing.expectError(error.Timeout, fetch.run("127.0.0.1", listener.port));
    const elapsed_ms = (socket.nowNs() - started) / std.time.ns_per_ms;
    try testing.expect(elapsed_ms >= short.step_ms and elapsed_ms < short.request_ms);
}

test "tls: a server that isn't speaking TLS fails the handshake" {
    const fetch = try TestFetch.create(short);
    defer fetch.destroy();
    const listener: Listener = try .open();
    defer listener.close();
    const thread = try std.Thread.spawn(.{}, serve, .{ listener, "HTTP/1.1 400 Bad Request\r\n\r\n", 0 });
    defer thread.join();
    try testing.expectError(error.HandshakeFailed, fetch.run("127.0.0.1", listener.port));
}

test "tls: a server trickling bytes inside the step timeout hits the deadline" {
    const fetch = try TestFetch.create(.{ .connect_ms = 1_000, .step_ms = 1_000, .request_ms = 300 });
    defer fetch.destroy();
    const listener: Listener = try .open();
    defer listener.close();
    // A TLS record header, a byte every 100 ms: each read succeeds within the step
    // timeout, so only the deadline stops it.
    const thread = try std.Thread.spawn(.{}, serve, .{ listener, "\x16\x03\x03\x00\x40abcdefgh", 100 });
    defer thread.join();
    const started = socket.nowNs();
    try testing.expectError(error.Timeout, fetch.run("127.0.0.1", listener.port));
    const elapsed_ms = (socket.nowNs() - started) / std.time.ns_per_ms;
    try testing.expect(elapsed_ms >= 300 and elapsed_ms < 1_000);
}
