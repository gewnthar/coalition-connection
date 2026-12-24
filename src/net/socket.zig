//! Blocking TCP sockets for outgoing TLS, with a timeout on every step (roadmap core 7).
//!
//! Job:
//!   Connect to an address within a timeout, then give std's TLS client a `std.Io.Reader`
//!   and `std.Io.Writer` over the socket. Every read and write waits at most the socket's
//!   step timeout (SO_RCVTIMEO and SO_SNDTIMEO), and none starts after the request's
//!   deadline, so a server that stalls or trickles bytes can hold a worker only so long.
//!
//! Inputs:
//!   An address from the DNS lookup; the connect and step timeouts; a deadline on the
//!   monotonic clock.
//!
//! Outputs:
//!   A connected socket, or a named error. The reader and writer report failures through
//!   std's ReadFailed and WriteFailed, and keep the reason (`Failure`) for the caller.
//!
//! Only outgoing workers use this file: the event loop's own sockets are in src/io/.
//! Writes use MSG_NOSIGNAL, so a peer that closes never raises SIGPIPE.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const IpAddress = std.Io.net.IpAddress;

pub const ConnectError = error{
    /// The connection didn't complete within the connect timeout.
    Timeout,
    /// The peer refused, reset or couldn't be reached.
    ConnectFailed,
    /// No socket could be made (descriptor or memory limits).
    SystemResources,
};

/// Why a read or write failed.
pub const Failure = enum { none, timeout, closed, io };

/// Nanoseconds on the monotonic clock.
pub fn nowNs() u64 {
    var time: linux.timespec = undefined;
    const rc = linux.clock_gettime(.MONOTONIC, &time);
    // CLOCK_MONOTONIC can't fail on Linux with a valid pointer.
    assert(linux.errno(rc) == .SUCCESS);
    assert(time.sec >= 0);
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

const Storage = extern union { any: linux.sockaddr, in: linux.sockaddr.in, in6: linux.sockaddr.in6 };

fn toSockaddr(address: *const IpAddress, storage: *Storage) linux.socklen_t {
    switch (address.*) {
        .ip4 => |ip4| {
            storage.* = .{ .in = .{
                .port = std.mem.nativeToBig(u16, ip4.port),
                .addr = @bitCast(ip4.bytes),
            } };
            assert(std.mem.bigToNative(u16, storage.in.port) == ip4.port);
            return @sizeOf(linux.sockaddr.in);
        },
        .ip6 => |ip6| {
            storage.* = .{ .in6 = .{
                .port = std.mem.nativeToBig(u16, ip6.port),
                .flowinfo = ip6.flow,
                .addr = ip6.bytes,
                .scope_id = ip6.interface.index,
            } };
            assert(std.mem.eql(u8, &storage.in6.addr, &ip6.bytes));
            return @sizeOf(linux.sockaddr.in6);
        },
    }
}

/// Connects within `connect_timeout_ms`, then sets `step_timeout_ms` on every later read
/// and write. The socket is blocking once this returns; the caller closes it.
pub fn connect(address: *const IpAddress, connect_timeout_ms: u32, step_timeout_ms: u32) ConnectError!linux.fd_t {
    assert(connect_timeout_ms > 0);
    assert(step_timeout_ms > 0);
    var storage: Storage = undefined;
    const length = toSockaddr(address, &storage);
    const flags = linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC;
    const socket_rc = linux.socket(storage.any.family, flags, 0);
    if (linux.errno(socket_rc) != .SUCCESS) return error.SystemResources;
    const fd: linux.fd_t = @intCast(socket_rc);
    errdefer _ = linux.close(fd);
    switch (linux.errno(linux.connect(fd, &storage.any, length))) {
        .SUCCESS, .INPROGRESS => {},
        .NOMEM, .NOBUFS, .AGAIN => return error.SystemResources,
        else => return error.ConnectFailed,
    }
    try waitWritable(fd, connect_timeout_ms);
    var socket_error: i32 = 0;
    var size: linux.socklen_t = @sizeOf(i32);
    const get_rc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&socket_error), &size);
    if (linux.errno(get_rc) != .SUCCESS or socket_error != 0) return error.ConnectFailed;
    try makeBlocking(fd, step_timeout_ms);
    assert(fd >= 0);
    return fd;
}

/// Waits until a connecting socket is writable. An interrupted wait starts over with the
/// time left, so signals can't stretch the timeout.
fn waitWritable(fd: linux.fd_t, timeout_ms: u32) ConnectError!void {
    assert(timeout_ms <= std.math.maxInt(i32));
    const deadline = nowNs() + @as(u64, timeout_ms) * std.time.ns_per_ms;
    for (0..interrupts_max) |_| {
        const now = nowNs();
        if (now >= deadline) return error.Timeout;
        // At most timeout_ms whole milliseconds, rounded up, so it fits an i32.
        const left: u64 = (deadline - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        assert(left > 0 and left <= timeout_ms);
        const left_ms: i32 = @intCast(left);
        var poll_fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
        const rc = linux.poll(&poll_fds, 1, left_ms);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.ConnectFailed,
        }
        if (rc == 0) return error.Timeout;
        assert(poll_fds[0].revents != 0);
        return;
    }
    return error.Timeout;
}

/// Interrupted waits retried before giving up.
const interrupts_max: u32 = 1024;

fn makeBlocking(fd: linux.fd_t, step_timeout_ms: u32) ConnectError!void {
    assert(fd >= 0);
    assert(step_timeout_ms > 0);
    const status = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(status) != .SUCCESS) return error.SystemResources;
    const blocking = status & ~@as(usize, 1 << @bitOffsetOf(linux.O, "NONBLOCK"));
    if (linux.errno(linux.fcntl(fd, linux.F.SETFL, blocking)) != .SUCCESS) return error.SystemResources;
    const timeout: linux.timeval = .{
        .sec = @intCast(step_timeout_ms / 1000),
        .usec = @intCast((step_timeout_ms % 1000) * 1000),
    };
    const bytes = std.mem.asBytes(&timeout);
    for ([_]u32{ linux.SO.RCVTIMEO, linux.SO.SNDTIMEO }) |option| {
        const rc = linux.setsockopt(fd, linux.SOL.SOCKET, option, bytes.ptr, bytes.len);
        if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
    }
}

/// A `std.Io.Reader` over a blocking socket. No read starts after `deadline_ns`.
pub const Reader = struct {
    interface: std.Io.Reader,
    fd: linux.fd_t,
    deadline_ns: u64,
    failure: Failure = .none,

    pub fn init(fd: linux.fd_t, buffer: []u8, deadline_ns: u64) Reader {
        assert(fd >= 0);
        assert(buffer.len > 0);
        return .{
            .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
            .fd = fd,
            .deadline_ns = deadline_ns,
        };
    }

    fn stream(interface: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Reader = @alignCast(@fieldParentPtr("interface", interface));
        assert(self.fd >= 0);
        // A failed reader stays failed: std may ask again after an error.
        switch (self.failure) {
            .none => {},
            .closed => return error.EndOfStream,
            .timeout, .io => return error.ReadFailed,
        }
        if (nowNs() >= self.deadline_ns) return self.fail(.timeout);
        const destination = limit.slice(try writer.writableSliceGreedy(1));
        if (destination.len == 0) return 0;
        const rc = linux.read(self.fd, destination.ptr, destination.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            // No progress; the caller asks again.
            .INTR => return 0,
            .AGAIN => return self.fail(.timeout),
            else => return self.fail(.io),
        }
        if (rc == 0) {
            self.failure = .closed;
            return error.EndOfStream;
        }
        assert(rc <= destination.len);
        writer.advance(rc);
        return rc;
    }

    fn fail(self: *Reader, failure: Failure) error{ReadFailed} {
        assert(failure != .none);
        assert(self.failure == .none);
        self.failure = failure;
        return error.ReadFailed;
    }
};

/// A `std.Io.Writer` over a blocking socket. No write starts after `deadline_ns`.
pub const Writer = struct {
    interface: std.Io.Writer,
    fd: linux.fd_t,
    deadline_ns: u64,
    failure: Failure = .none,

    pub fn init(fd: linux.fd_t, buffer: []u8, deadline_ns: u64) Writer {
        assert(fd >= 0);
        assert(buffer.len > 0);
        return .{
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer, .end = 0 },
            .fd = fd,
            .deadline_ns = deadline_ns,
        };
    }

    /// Sends the buffered bytes first, then the first data that isn't empty. Returns how
    /// many bytes of `data` were sent, as std's Writer asks.
    fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Writer = @alignCast(@fieldParentPtr("interface", interface));
        assert(data.len > 0);
        if (interface.end > 0) {
            const sent = try self.send(interface.buffer[0..interface.end]);
            return interface.consume(sent);
        }
        for (data[0 .. data.len - 1]) |bytes| {
            if (bytes.len > 0) return self.send(bytes);
        }
        const pattern = data[data.len - 1];
        if (splat == 0 or pattern.len == 0) return 0;
        return self.send(pattern);
    }

    fn send(self: *Writer, bytes: []const u8) std.Io.Writer.Error!usize {
        assert(bytes.len > 0);
        assert(self.fd >= 0);
        if (self.failure != .none) return error.WriteFailed;
        if (nowNs() >= self.deadline_ns) return self.fail(.timeout);
        const rc = linux.sendto(self.fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => return 0,
            .AGAIN => return self.fail(.timeout),
            .PIPE, .CONNRESET => return self.fail(.closed),
            else => return self.fail(.io),
        }
        assert(rc <= bytes.len);
        return rc;
    }

    fn fail(self: *Writer, failure: Failure) error{WriteFailed} {
        assert(failure != .none);
        assert(self.failure == .none);
        self.failure = failure;
        return error.WriteFailed;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn socketPair() ![2]linux.fd_t {
    var fds: [2]linux.fd_t = undefined;
    const flags = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, flags, 0, &fds)));
    return fds;
}

fn setTimeout(fd: linux.fd_t) !void {
    const timeout: linux.timeval = .{ .sec = 0, .usec = 100_000 };
    const bytes = std.mem.asBytes(&timeout);
    for ([_]u32{ linux.SO.RCVTIMEO, linux.SO.SNDTIMEO }) |option| {
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setsockopt(fd, linux.SOL.SOCKET, option, bytes.ptr, bytes.len)));
    }
}

fn readAll(fd: linux.fd_t, buffer: []u8) ![]u8 {
    const rc = linux.read(fd, buffer.ptr, buffer.len);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    return buffer[0..rc];
}

const far = std.math.maxInt(u64);

test "socket: the writer sends buffered bytes first, then the data, splat included" {
    const fds = try socketPair();
    defer for (fds) |fd| {
        _ = linux.close(fd);
    };
    var buffer: [4]u8 = undefined;
    var writer: Writer = .init(fds[0], &buffer, far);
    try writer.interface.writeAll("ab");
    // Too long for the buffer: drain sends "ab" first, then the rest in order.
    try writer.interface.writeAll("cdefgh");
    try writer.interface.splatBytesAll("xy", 3);
    try writer.interface.flush();
    var received: [64]u8 = undefined;
    try testing.expectEqualStrings("abcdefghxyxyxy", try readAll(fds[1], &received));
    try testing.expectEqual(Failure.none, writer.failure);
}

test "socket: the reader reads, then reports the end and keeps reporting it" {
    const fds = try socketPair();
    defer _ = linux.close(fds[0]);
    const sent = "hello";
    try testing.expectEqual(@as(usize, sent.len), linux.write(fds[1], sent, sent.len));
    _ = linux.close(fds[1]);
    var buffer: [16]u8 = undefined;
    var reader: Reader = .init(fds[0], &buffer, far);
    var out: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 5), try reader.interface.readSliceShort(&out));
    try testing.expectEqualStrings(sent, out[0..5]);
    try testing.expectError(error.EndOfStream, reader.interface.takeByte());
    try testing.expectError(error.EndOfStream, reader.interface.takeByte());
    try testing.expectEqual(Failure.closed, reader.failure);
}

test "socket: a read past the step timeout or the deadline fails as a timeout" {
    const fds = try socketPair();
    defer for (fds) |fd| {
        _ = linux.close(fd);
    };
    try setTimeout(fds[0]);
    var buffer: [16]u8 = undefined;
    var waiting: Reader = .init(fds[0], &buffer, far);
    try testing.expectError(error.ReadFailed, waiting.interface.takeByte());
    try testing.expectEqual(Failure.timeout, waiting.failure);
    // Sticky: a later read fails the same way without touching the socket.
    try testing.expectError(error.ReadFailed, waiting.interface.takeByte());
    try testing.expectEqual(@as(usize, 1), linux.write(fds[1], "z", 1));
    var late: Reader = .init(fds[0], &buffer, nowNs());
    try testing.expectError(error.ReadFailed, late.interface.takeByte());
    try testing.expectEqual(Failure.timeout, late.failure);
}

test "socket: a write past the deadline, or to a closed peer, fails with its reason" {
    const fds = try socketPair();
    defer _ = linux.close(fds[0]);
    var buffer: [4]u8 = undefined;
    var late: Writer = .init(fds[0], &buffer, nowNs());
    try testing.expectError(error.WriteFailed, late.interface.writeAll("too long"));
    try testing.expectEqual(Failure.timeout, late.failure);
    _ = linux.close(fds[1]);
    var closed: Writer = .init(fds[0], &buffer, far);
    // MSG_NOSIGNAL: EPIPE comes back as an error instead of killing the process.
    try testing.expectError(error.WriteFailed, closed.interface.writeAll("too long"));
    try testing.expectEqual(Failure.closed, closed.failure);
}

test "socket: a refused connect is named, and the address keeps its port" {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: linux.fd_t = @intCast(rc);
    var address: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    var length: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(fd, @ptrCast(&address), length)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(fd, @ptrCast(&address), &length)));
    // Bound but not listening: a connect to it is refused.
    defer _ = linux.close(fd);
    const target: IpAddress = .{ .ip4 = .loopback(std.mem.bigToNative(u16, address.port)) };
    try testing.expectError(error.ConnectFailed, connect(&target, 1_000, 1_000));
}
