//! Outgoing connects in flight, for the two real I/O types (`real.zig` and `epoll.zig`).
//!
//! Job: hold what a connect needs between its submit and its completion: the socket opened
//! for it, the address the kernel reads, its deadline and whether the deadline has passed.
//! Both types open, expire and close connects through the same calls and map every errno
//! through the same table, so a connect ends the same way on either.
//!
//! A connect's socket is opened at submit, non-blocking and close-on-exec. When the process
//! or the system is out of descriptors or memory, nothing is opened and the connect
//! completes with `error.Backpressure` without trying; with IPv6 switched off, or a security
//! policy refusing the socket, it completes with `error.Unreachable`. Any other errno from
//! socket(2) completes as `error.Backpressure` and is counted, never stopping the process.
//! The kernel copies the address only when it starts the connect, which on io_uring may be after `submit` returns, so the address lives
//! here, in a fixed record, until the connect completes.
//!
//! Deadlines: `expire` marks every connect whose deadline has passed. The io_uring type then
//! shuts its socket down, which aborts a connect still waiting for an answer, so the ring
//! completes it at once; the epoll type finishes it on the spot. Either way a connect marked
//! expired completes with `error.TimedOut`, even if the answer raced the shutdown, and its
//! socket is closed: the caller asked for a connection within its deadline.
//!
//! Inputs: connects with their slot, address and deadline; clock readings.
//! Outputs: sockets and addresses for the kernel, expired connects, and every errno mapped to
//! an `io.ConnectError` or a stop.
//! Limits: `constants.io_connects_in_flight_max` records, as `io.SlotShare` lets in.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("../constants.zig");
const io = @import("root.zig");

pub const records_max: u32 = constants.io_connects_in_flight_max;

/// The address as the kernel reads it, for either family.
pub const Sockaddr = extern union {
    in: linux.sockaddr.in,
    in6: linux.sockaddr.in6,
};

pub const Record = struct {
    /// The I/O type's slot the connect holds.
    slot: u32,
    /// Its socket, or -1 when none could be opened (`early` says why).
    socket: io.Socket,
    /// Set when the socket couldn't be opened: the connect completes with it untried.
    early: ?io.ConnectError,
    deadline: io.Instant,
    /// The deadline has passed: the connect completes with `error.TimedOut`.
    expired: bool,
    address: Sockaddr,
    address_len: linux.socklen_t,
    /// The epoll type has registered the socket for its edges.
    registered: bool,
    in_use: bool,
};

/// What an errno from connect(2), or from SO_ERROR after one, means. `bug` can only mean a
/// bug in the I/O type or its caller, and stops the process. `undocumented` is an errno
/// connect(2) isn't documented to return; it completes as `Backpressure` and is counted.
pub const ErrnoMeaning = union(enum) {
    failed: io.ConnectError,
    bug,
    undocumented,
};

pub fn connectErrno(err: linux.E) ErrnoMeaning {
    assert(@backingInt(err) < 4096); // A kernel errno, from a negated result or SO_ERROR.
    assert(err != .SUCCESS);
    // The I/O types handle both before they ask: each means the connect is still going.
    assert(err != .INPROGRESS and err != .ALREADY);
    const meaning: ErrnoMeaning = switch (err) {
        .CONNREFUSED, .CONNRESET, .CONNABORTED => .{ .failed = error.Refused },
        .TIMEDOUT => .{ .failed = error.TimedOut },
        .NETUNREACH, .HOSTUNREACH, .NETDOWN, .HOSTDOWN, .AFNOSUPPORT, .ACCES, .PERM => .{
            .failed = error.Unreachable,
        },
        // Out of local ports or kernel memory, interrupted, or cancelled by the ring itself.
        .AGAIN, .ADDRNOTAVAIL, .ADDRINUSE, .NOBUFS, .NOMEM, .INTR, .CANCELED => .{
            .failed = error.Backpressure,
        },
        .BADF, .NOTSOCK, .FAULT, .ISCONN, .INVAL, .PROTOTYPE => .bug,
        else => .undocumented,
    };
    return meaning;
}

/// What an errno from socket(2), opening a connect's socket, means. The call's arguments are
/// constants, so no errno can point at a caller: `unexpected` completes as `Backpressure` and
/// is counted, never a stop. EINVAL lands there too: with constant arguments it can only mean
/// a kernel without SOCK_NONBLOCK or SOCK_CLOEXEC.
pub const SocketMeaning = union(enum) {
    failed: io.ConnectError,
    unexpected,
};

pub fn socketErrno(err: linux.E) SocketMeaning {
    assert(@backingInt(err) < 4096); // A kernel errno, from a negated result.
    assert(err != .SUCCESS);
    const meaning: SocketMeaning = switch (err) {
        .MFILE, .NFILE, .NOBUFS, .NOMEM => .{ .failed = error.Backpressure },
        // No such family, type or protocol here (IPv6 switched off), or a security policy
        // (seccomp, an LSM, a sandbox) refuses the socket: no connect can get out.
        .AFNOSUPPORT, .PROTONOSUPPORT, .SOCKTNOSUPPORT, .ACCES, .PERM => .{
            .failed = error.Unreachable,
        },
        else => .unexpected,
    };
    return meaning;
}

pub const Connects = struct {
    records: [records_max]Record,
    in_use: u32,
    /// Connects whose deadline passed, and connects a full table closed. For metrics.
    expired_count: u64,
    table_full_count: u64,
    /// Connects that failed with an errno connect(2) doesn't document, or one from socket(2)
    /// that `socketErrno` calls unexpected, each completed as `Backpressure`, and the latest such
    /// errno. For metrics.
    errno_undocumented_count: u64,
    errno_undocumented_last: linux.E,

    pub const empty: Connects = .{
        .records = @splat(.{
            .slot = 0,
            .socket = -1,
            .early = null,
            .deadline = 0,
            .expired = false,
            .address = .{ .in = .{ .port = 0, .addr = 0 } },
            .address_len = 0,
            .registered = false,
            .in_use = false,
        }),
        .in_use = 0,
        .expired_count = 0,
        .table_full_count = 0,
        .errno_undocumented_count = 0,
        .errno_undocumented_last = .SUCCESS,
    };

    /// Takes a record for a connect on `slot`, submitted at `reading`, and opens its socket.
    /// Returns the record's index. `SlotShare` let the connect in, so a record is free.
    pub fn open(self: *Connects, slot: u32, connect: io.Connect, reading: io.Instant) u32 {
        assertConnect(connect);
        assert(self.in_use < records_max);
        // A clock reading has centuries of room below the top of a u64.
        assert(reading <= std.math.maxInt(io.Instant) - connect.timeout_ns);
        var index: u32 = 0;
        while (index < records_max) : (index += 1) {
            if (!self.records[index].in_use) break;
        }
        assert(index < records_max); // Fewer than records_max are in use.
        const record = &self.records[index];
        record.* = .{
            .slot = slot,
            .socket = -1,
            .early = null,
            .deadline = reading + connect.timeout_ns,
            .expired = false,
            .address = undefined,
            .address_len = 0,
            .registered = false,
            .in_use = true,
        };
        record.address_len = fillSockaddr(&record.address, connect.address);
        self.opened(record, openSocket(connect.address.family));
        self.in_use += 1;
        assert((record.socket >= 0) != (record.early != null));
        return index;
    }

    /// Frees a record whose connect has completed. Its socket is closed or in the table by now.
    pub fn close(self: *Connects, index: u32) void {
        assert(index < records_max);
        assert(self.records[index].in_use);
        assert(self.in_use > 0);
        self.records[index].in_use = false;
        self.records[index].socket = -1;
        self.in_use -= 1;
    }

    /// Marks every connect in flight whose deadline is at or before `reading`, writes their
    /// record indices into `expired`, and returns how many. Each is marked once.
    pub fn expire(self: *Connects, reading: io.Instant, expired: *[records_max]u32) u32 {
        assert(self.in_use <= records_max);
        const expired_before = self.expired_count;
        var count: u32 = 0;
        var seen: u32 = 0;
        for (&self.records, 0..) |*record, index| {
            if (!record.in_use) continue;
            seen += 1;
            if (record.expired or record.early != null or reading < record.deadline) continue;
            // Only a connect with a socket can be waiting on the kernel.
            assert(record.socket >= 0);
            record.expired = true;
            expired[count] = @intCast(index);
            count += 1;
        }
        assert(seen == self.in_use);
        self.expired_count += count;
        assert(self.expired_count == expired_before + count);
        return count;
    }

    /// Records what socket(2) returned for `record`: its socket, or the error its connect
    /// completes with untried. Counts an errno `socketErrno` calls unexpected.
    fn opened(self: *Connects, record: *Record, rc: usize) void {
        assert(record.in_use);
        assert(record.socket == -1 and record.early == null);
        const undocumented_before = self.errno_undocumented_count;
        const err = linux.errno(rc);
        if (err == .SUCCESS) {
            const socket: io.Socket = @intCast(rc);
            // A new descriptor: never one of the three standard streams startup keeps.
            assert(socket > 2);
            record.socket = socket;
        } else switch (socketErrno(err)) {
            .failed => |result| record.early = result,
            .unexpected => {
                self.errno_undocumented_count += 1;
                self.errno_undocumented_last = err;
                record.early = error.Backpressure;
            },
        }
        assert((record.socket >= 0) != (record.early != null));
        assert(self.errno_undocumented_count - undocumented_before <= 1);
    }

    /// The error a failed connect's errno means; stops the process on a bug, and counts an
    /// errno connect(2) doesn't document before treating it as `Backpressure`.
    pub fn failed(self: *Connects, err: linux.E) io.ConnectError {
        assert(err != .SUCCESS);
        assert((self.errno_undocumented_count == 0) == (self.errno_undocumented_last == .SUCCESS));
        return switch (connectErrno(err)) {
            .failed => |result| result,
            .bug => std.debug.panic("connect: errno {d}", .{@backingInt(err)}),
            .undocumented => undocumented: {
                self.errno_undocumented_count += 1;
                self.errno_undocumented_last = err;
                break :undocumented error.Backpressure;
            },
        };
    }
};

/// Preconditions on a connect: a caller that breaks one has a bug, so these assert.
pub fn assertConnect(connect: io.Connect) void {
    connect.address.assertValid();
    assert(connect.timeout_ns > 0);
    assert(connect.timeout_ns <= constants.io_connect_timeout_max_ns);
}

/// Writes `address` as the kernel reads it into `target`, and returns its length.
fn fillSockaddr(target: *Sockaddr, address: io.Address) linux.socklen_t {
    address.assertValid();
    const port = std.mem.nativeToBig(u16, address.port);
    assert(port != 0);
    const length: linux.socklen_t = switch (address.family) {
        .ipv4 => ipv4: {
            target.* = .{ .in = .{ .port = port, .addr = @bitCast(address.bytes[0..4].*) } };
            break :ipv4 @sizeOf(linux.sockaddr.in);
        },
        .ipv6 => ipv6: {
            target.* = .{ .in6 = .{ .port = port, .flowinfo = 0, .addr = address.bytes, .scope_id = 0 } };
            break :ipv6 @sizeOf(linux.sockaddr.in6);
        },
    };
    // The family the kernel reads agrees with the length it is given.
    assert((length == @sizeOf(linux.sockaddr.in)) == (target.in.family == linux.AF.INET));
    return length;
}

/// Opens a non-blocking TCP socket for `family`, and returns socket(2)'s raw result.
fn openSocket(family: io.Address.Family) usize {
    comptime assert(linux.AF.INET != linux.AF.INET6);
    const domain: u32 = switch (family) {
        .ipv4 => linux.AF.INET,
        .ipv6 => linux.AF.INET6,
    };
    const flags = linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC;
    const rc = linux.socket(domain, flags, linux.IPPROTO.TCP);
    // A descriptor fits an i32, or the result is a negated errno.
    assert(linux.errno(rc) != .SUCCESS or rc <= std.math.maxInt(i32));
    assert(linux.errno(rc) == .SUCCESS or -%rc < 4096);
    return rc;
}

const testing = std.testing;

test "connects: every errno connect(2) documents maps to an error, a bug or undocumented" {
    try testing.expectEqual(ErrnoMeaning{ .failed = error.Refused }, connectErrno(.CONNREFUSED));
    try testing.expectEqual(ErrnoMeaning{ .failed = error.TimedOut }, connectErrno(.TIMEDOUT));
    try testing.expectEqual(ErrnoMeaning{ .failed = error.Unreachable }, connectErrno(.NETUNREACH));
    try testing.expectEqual(ErrnoMeaning{ .failed = error.Unreachable }, connectErrno(.ACCES));
    try testing.expectEqual(ErrnoMeaning{ .failed = error.Unreachable }, connectErrno(.PERM));
    try testing.expectEqual(ErrnoMeaning{ .failed = error.Backpressure }, connectErrno(.ADDRNOTAVAIL));
    try testing.expectEqual(ErrnoMeaning{ .failed = error.Backpressure }, connectErrno(.CANCELED));
    try testing.expectEqual(ErrnoMeaning.bug, connectErrno(.BADF));
    try testing.expectEqual(ErrnoMeaning.bug, connectErrno(.ISCONN));
    try testing.expectEqual(ErrnoMeaning.undocumented, connectErrno(.NOENT));
}

test "connects: an undocumented errno completes as Backpressure and is counted" {
    var connects: Connects = .empty;
    try testing.expectEqual(error.Backpressure, connects.failed(.NOENT));
    try testing.expectEqual(error.Refused, connects.failed(.CONNREFUSED));
    try testing.expectEqual(@as(u64, 1), connects.errno_undocumented_count);
    try testing.expectEqual(linux.E.NOENT, connects.errno_undocumented_last);
}

test "connects: every errno socket(2) can give maps to an error or unexpected, never a stop" {
    const backpressure = [_]linux.E{ .MFILE, .NFILE, .NOBUFS, .NOMEM };
    for (backpressure) |err| {
        try testing.expectEqual(SocketMeaning{ .failed = error.Backpressure }, socketErrno(err));
    }
    const unreachable_errnos = [_]linux.E{ .AFNOSUPPORT, .PROTONOSUPPORT, .SOCKTNOSUPPORT, .ACCES, .PERM };
    for (unreachable_errnos) |err| {
        try testing.expectEqual(SocketMeaning{ .failed = error.Unreachable }, socketErrno(err));
    }
    try testing.expectEqual(SocketMeaning.unexpected, socketErrno(.INVAL));
    try testing.expectEqual(SocketMeaning.unexpected, socketErrno(.NOENT));
}

/// socket(2)'s raw result for `err`, as the kernel returns it.
fn negated(err: linux.E) usize {
    return @bitCast(-@as(isize, @backingInt(err)));
}

/// What `opened` records for socket(2)'s result `rc` in a fresh record of `connects`.
fn openedWith(connects: *Connects, rc: usize) Record {
    const record = &connects.records[0];
    record.* = Connects.empty.records[0];
    record.in_use = true;
    connects.opened(record, rc);
    return record.*;
}

test "connects: a socket that can't be opened completes untried with its error, uncounted" {
    var connects: Connects = .empty;
    const cases = [_]struct { err: linux.E, early: io.ConnectError }{
        .{ .err = .ACCES, .early = error.Unreachable },
        .{ .err = .PERM, .early = error.Unreachable },
        .{ .err = .AFNOSUPPORT, .early = error.Unreachable },
        .{ .err = .PROTONOSUPPORT, .early = error.Unreachable },
        .{ .err = .MFILE, .early = error.Backpressure },
        .{ .err = .NOBUFS, .early = error.Backpressure },
    };
    for (cases) |case| {
        const record = openedWith(&connects, negated(case.err));
        try testing.expectEqual(@as(io.Socket, -1), record.socket);
        try testing.expectEqual(@as(?io.ConnectError, case.early), record.early);
    }
    try testing.expectEqual(@as(u64, 0), connects.errno_undocumented_count);
}

test "connects: an unexpected socket errno completes as Backpressure and is counted" {
    var connects: Connects = .empty;
    const first = openedWith(&connects, negated(.NOENT));
    try testing.expectEqual(@as(io.Socket, -1), first.socket);
    try testing.expectEqual(@as(?io.ConnectError, error.Backpressure), first.early);
    const second = openedWith(&connects, negated(.INVAL));
    try testing.expectEqual(@as(?io.ConnectError, error.Backpressure), second.early);
    try testing.expectEqual(@as(u64, 2), connects.errno_undocumented_count);
    try testing.expectEqual(linux.E.INVAL, connects.errno_undocumented_last);
}

test "connects: a record keeps its address and deadline, expires once, and is freed" {
    var connects: Connects = .empty;
    const address = io.Address.ipv4(.{ 127, 0, 0, 1 }, 6379);
    const index = connects.open(7, .{ .address = address, .timeout_ns = 100 }, 1_000);
    const record = connects.records[index];
    try testing.expect(record.socket >= 0);
    try testing.expectEqual(@as(io.Instant, 1_100), record.deadline);
    try testing.expectEqual(@as(u16, 6379), std.mem.bigToNative(u16, record.address.in.port));
    try testing.expectEqual([4]u8{ 127, 0, 0, 1 }, @as([4]u8, @bitCast(record.address.in.addr)));
    var expired: [records_max]u32 = undefined;
    try testing.expectEqual(@as(u32, 0), connects.expire(1_099, &expired));
    try testing.expectEqual(@as(u32, 1), connects.expire(1_100, &expired));
    try testing.expectEqual(index, expired[0]);
    try testing.expectEqual(@as(u32, 0), connects.expire(5_000, &expired));
    _ = linux.close(record.socket);
    connects.close(index);
    try testing.expectEqual(@as(u32, 0), connects.in_use);
    try testing.expectEqual(@as(u64, 1), connects.expired_count);
}

test "connects: an IPv6 address is laid out for the kernel" {
    var target: Sockaddr = undefined;
    var bytes: [16]u8 = @splat(0);
    bytes[15] = 1;
    const length = fillSockaddr(&target, io.Address.ipv6(bytes, 5432));
    try testing.expectEqual(@as(linux.socklen_t, @sizeOf(linux.sockaddr.in6)), length);
    try testing.expectEqual(@as(u16, linux.AF.INET6), target.in6.family);
    try testing.expectEqual(bytes, target.in6.addr);
    try testing.expectEqual(@as(u16, 5432), std.mem.bigToNative(u16, target.in6.port));
}
