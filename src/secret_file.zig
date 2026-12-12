//! Secret files: the EVE client secret and the Valkey password, each read
//! once at startup from a file the container runtime mounts (a Podman secret).
//!
//! Job:
//!   Read one small file whole into the caller's buffer, after checking it is a regular file
//!   owned by the server's user or by root that neither its group nor others may read or
//!   write. One trailing newline is dropped, since a secret made with `echo` or a text
//!   editor ends with one. (Valkey's start script drops every trailing newline; a second
//!   one is kept here and refused by the caller's rules, never sent as part of a secret.)
//!
//! Inputs:
//!   The file's path and a buffer of `secret_file_size_max` bytes.
//!
//! Outputs:
//!   The secret, a slice of the buffer, or a named error. The secret's own rules (its
//!   characters and length) are the caller's to check; this file says only that it is
//!   neither empty nor too long. Nothing here logs the secret or any byte of it.
//!
//! Limits (src/constants.zig):
//!   secret_file_size_max, config_read_attempts_max.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("constants.zig");

pub const size_max = constants.secret_file_size_max;

pub const Error = error{
    /// The file could not be opened or is not a regular file, or the kernel couldn't say
    /// its type, mode or owner.
    SecretUnavailable,
    /// The file belongs to a user other than the server's and other than root.
    SecretOwnerWrong,
    /// The file's group or others may read or write it.
    SecretOpenToOthers,
    /// A read failed part way, or took more than `config_read_attempts_max` calls.
    SecretReadFailed,
    /// The file holds more than `secret_file_size_max` bytes.
    SecretTooLong,
    /// The file is empty, or holds only a newline.
    SecretEmpty,
};

const root_uid: linux.uid_t = 0;

/// Reads the secret at `path` into `buffer`, for a server running as its effective user.
pub fn read(path: [:0]const u8, buffer: *[size_max]u8) Error![]const u8 {
    assert(path.len > 0);
    assert(path[0] == '/');
    return readAs(path, buffer, linux.geteuid());
}

/// `read` for a server running as `server_uid`, so tests can check the owner rule.
fn readAs(path: [:0]const u8, buffer: *[size_max]u8, server_uid: linux.uid_t) Error![]const u8 {
    assert(path.len > 0);
    assert(server_uid != std.math.maxInt(linux.uid_t));
    // Non-blocking, so a FIFO at the path can't stall startup in open.
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOCTTY = true, .NONBLOCK = true };
    const open_rc = linux.open(path, flags, 0);
    if (linux.errno(open_rc) != .SUCCESS) return error.SecretUnavailable;
    const fd: linux.fd_t = @intCast(open_rc);
    defer _ = linux.close(fd);
    try checkFile(fd, server_uid);
    // One byte past the limit, so a file too long is seen.
    var room: [size_max + 1]u8 = undefined;
    // Wiped on every path, a failed read's partial bytes too.
    defer std.crypto.secureZero(u8, &room);
    const len = try readAll(fd, &room);
    if (len > size_max) return error.SecretTooLong;
    const trimmed: u32 = if (len > 0 and room[len - 1] == '\n') len - 1 else len;
    if (trimmed == 0) return error.SecretEmpty;
    @memcpy(buffer[0..trimmed], room[0..trimmed]);
    assert(trimmed < len or room[len - 1] != '\n');
    return buffer[0..trimmed];
}

/// A regular file, owned by `server_uid` or root, with no bit for its group or others.
/// The checks run on the descriptor, so the file checked is the file read.
fn checkFile(fd: linux.fd_t, server_uid: linux.uid_t) Error!void {
    assert(fd >= 0);
    assert(server_uid != std.math.maxInt(linux.uid_t));
    var status: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .UID = true }, &status);
    if (linux.errno(rc) != .SUCCESS) return error.SecretUnavailable;
    if (!status.mask.TYPE or !status.mask.MODE or !status.mask.UID) return error.SecretUnavailable;
    if (!linux.S.ISREG(status.mode)) return error.SecretUnavailable;
    if (status.uid != server_uid and status.uid != root_uid) return error.SecretOwnerWrong;
    if (status.mode & 0o077 != 0) return error.SecretOpenToOthers;
}

/// Reads from `fd` until end of file or until `room` is full.
fn readAll(fd: linux.fd_t, room: []u8) Error!u32 {
    assert(fd >= 0);
    assert(room.len > 0 and room.len <= std.math.maxInt(u32));
    var len: u32 = 0;
    var attempts: u32 = 0;
    while (len < room.len) : (attempts += 1) {
        if (attempts == constants.config_read_attempts_max) return error.SecretReadFailed;
        const rest = room[len..];
        const rc = linux.read(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                assert(rc <= rest.len);
                len += @intCast(rc);
            },
            .INTR => {},
            else => return error.SecretReadFailed,
        }
    }
    assert(len <= room.len);
    return len;
}

const testing = std.testing;

/// Writes `bytes` to a new file named `name` in `dir` with `mode`, and returns its path.
fn testFile(dir: []const u8, name: []const u8, bytes: []const u8, mode: linux.mode_t, path: *[128:0]u8) ![:0]const u8 {
    assert(dir.len > 0 and name.len > 0);
    assert(mode <= 0o777);
    const written = try std.fmt.bufPrintSentinel(path, "{s}/{s}", .{ dir, name }, 0);
    const rc = linux.open(written, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, mode);
    if (linux.errno(rc) != .SUCCESS) return error.TestSetup;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    if (bytes.len > 0 and linux.write(fd, bytes.ptr, bytes.len) != bytes.len) return error.TestSetup;
    // The umask may have cleared bits the test wants.
    if (linux.errno(linux.fchmod(fd, mode)) != .SUCCESS) return error.TestSetup;
    return written;
}

const TestDir = struct {
    bytes: [64:0]u8 = undefined,
    path: [:0]const u8 = "",

    fn make(self: *TestDir) !void {
        assert(self.path.len == 0);
        var random: [8]u8 = undefined;
        if (linux.getrandom(&random, random.len, 0) != random.len) return error.TestSetup;
        self.path = try std.fmt.bufPrintSentinel(&self.bytes, "/tmp/secret-test-{x}", .{&random}, 0);
        if (linux.errno(linux.mkdir(self.path, 0o700)) != .SUCCESS) return error.TestSetup;
        assert(self.path.len > 0);
    }

    fn remove(self: *TestDir, names: []const []const u8) void {
        assert(self.path.len > 0);
        assert(names.len > 0);
        for (names) |name| {
            var path: [128:0]u8 = undefined;
            const full = std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ self.path, name }, 0) catch continue;
            _ = linux.unlink(full);
        }
        _ = linux.rmdir(self.path);
    }
};

test "secret_file: a secret is read whole, with one trailing newline dropped" {
    var dir: TestDir = .{};
    try dir.make();
    defer dir.remove(&.{ "a", "b", "c", "d" });
    var buffer: [size_max]u8 = undefined;
    var path: [128:0]u8 = undefined;
    try testing.expectEqualStrings("s3cret", try read(try testFile(dir.path, "a", "s3cret\n", 0o400, &path), &buffer));
    try testing.expectEqualStrings("s3cret", try read(try testFile(dir.path, "b", "s3cret", 0o600, &path), &buffer));
    // Only one newline goes; a second is the secret's own, for the caller's rules to refuse.
    try testing.expectEqualStrings("s3cret\n", try read(try testFile(dir.path, "c", "s3cret\n\n", 0o400, &path), &buffer));
    const longest: [size_max]u8 = @splat('x');
    try testing.expectEqualStrings(&longest, try read(try testFile(dir.path, "d", &longest, 0o400, &path), &buffer));
}

test "secret_file: an empty, too long, missing or shared file is refused by name" {
    var dir: TestDir = .{};
    try dir.make();
    defer dir.remove(&.{ "e", "n", "l", "g", "o", "w" });
    var buffer: [size_max]u8 = undefined;
    var path: [128:0]u8 = undefined;
    try testing.expectError(error.SecretEmpty, read(try testFile(dir.path, "e", "", 0o400, &path), &buffer));
    try testing.expectError(error.SecretEmpty, read(try testFile(dir.path, "n", "\n", 0o400, &path), &buffer));
    const too_long: [size_max + 1]u8 = @splat('x');
    try testing.expectError(error.SecretTooLong, read(try testFile(dir.path, "l", &too_long, 0o400, &path), &buffer));
    try testing.expectError(error.SecretOpenToOthers, read(try testFile(dir.path, "g", "s", 0o440, &path), &buffer));
    try testing.expectError(error.SecretOpenToOthers, read(try testFile(dir.path, "o", "s", 0o404, &path), &buffer));
    try testing.expectError(error.SecretOpenToOthers, read(try testFile(dir.path, "w", "s", 0o602, &path), &buffer));
    try testing.expectError(error.SecretUnavailable, read("/nonexistent/secret", &buffer));
    try testing.expectError(error.SecretUnavailable, read(dir.path, &buffer));
}

test "secret_file: only the server's user or root may own the file" {
    var dir: TestDir = .{};
    try dir.make();
    defer dir.remove(&.{"a"});
    var buffer: [size_max]u8 = undefined;
    var path: [128:0]u8 = undefined;
    const file = try testFile(dir.path, "a", "s", 0o400, &path);
    const own = linux.geteuid();
    // The test's file is its own user's: refused for a server running as anyone else,
    // unless the test runs as root, whom every server accepts.
    const other: linux.uid_t = if (own == 54321) 54322 else 54321;
    if (own == root_uid) {
        try testing.expectEqualStrings("s", try readAs(file, &buffer, other));
    } else {
        try testing.expectError(error.SecretOwnerWrong, readAs(file, &buffer, other));
    }
    try testing.expectEqualStrings("s", try readAs(file, &buffer, own));
}
