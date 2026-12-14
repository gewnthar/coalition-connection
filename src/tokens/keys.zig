//! Token keys: the key file, read once at startup into fixed arrays.
//!
//! The file is binary: one record per key, the current key first, then at most one previous
//! key. A record is the key's ID (one byte) followed by its 32 key bytes, so a file is
//! exactly 33 or 66 bytes long. Any other length, a repeated key ID or a key of all zero
//! bytes is refused with its own error, and the server refuses to start.
//!
//! The file is read through the config file's reader, so it gets the same checks: a regular
//! file, owned by the server's user or by root, writable by neither its group nor others,
//! and, since it holds keys, readable by neither of them either.
//! Every buffer that held key bytes on the way in is wiped before `load` returns.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const testing = std.testing;
const linux = std.os.linux;
const constants = @import("../constants.zig");
const config = @import("../config.zig");

const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;

pub const key_length: u32 = Aead.key_length;
pub const keys_max: u8 = constants.token_keys_max;

/// One record of the key file: the key's ID, then its bytes.
pub const record_size: u32 = 1 + key_length;

/// The largest key file: one record per key.
pub const file_size_max: u32 = record_size * keys_max;

/// The read buffer `config.readFile` needs: the config file's largest size, one byte more
/// so a larger file is seen, and the sentinel.
const read_buffer_size: u32 = constants.config_file_size_max + 2;

comptime {
    assert(file_size_max <= constants.config_file_size_max);
    assert(key_length == 32);
}

pub const ParseError = error{
    /// The file is empty: no current key.
    KeyFileEmpty,
    /// The file's length is not a whole number of 33-byte records, so a key in it is the
    /// wrong size.
    KeySizeWrong,
    /// The file holds more than `token_keys_max` keys.
    KeysTooMany,
    /// Two records carry the same key ID, so a stored token's key would be ambiguous.
    KeyIdDuplicate,
    /// A key is all zero bytes: a file that was made but never filled.
    KeyZero,
    /// Two records hold the same key bytes, which would let a row move between key IDs.
    KeyDuplicate,
};

pub const LoadError = ParseError || error{
    /// The file is missing, unreadable, or not a regular file.
    KeyFileUnavailable,
    /// The file belongs to a user other than the server's and other than root.
    KeyFileOwnerWrong,
    /// The file is writable by its group or by others.
    KeyFileWritableByOthers,
    /// The file is readable by its group or by others, so another user may hold the keys.
    KeyFileReadableByOthers,
    /// A read failed part way, or took more read calls than the bound.
    KeyFileReadFailed,
    /// The file is larger than the config reader's limit, far past any key file.
    KeyFileTooLarge,
};

/// The keys from one key file. The first is the current key, which new tokens are
/// encrypted under; a second, if present, is the previous key, still used to decrypt.
pub const Keys = struct {
    ids: [keys_max]u8,
    bytes: [keys_max][key_length]u8,
    count: u8,

    /// Parses the key file's bytes into `out`, in place, so no copy of the keys is left in
    /// a returned value's stack frame. On an error `out` is wiped and holds no key.
    pub fn parse(file: []const u8, out: *Keys) ParseError!void {
        out.* = .{ .ids = @splat(0), .bytes = @splat(@splat(0)), .count = 0 };
        errdefer out.wipe();
        if (file.len == 0) return error.KeyFileEmpty;
        if (file.len % record_size != 0) return error.KeySizeWrong;
        if (file.len > file_size_max) return error.KeysTooMany;
        const count: u8 = @intCast(file.len / record_size);
        for (0..count) |index| {
            const record = file[index * record_size ..][0..record_size];
            const key = record[1..];
            if (out.find(record[0]) != null) return error.KeyIdDuplicate;
            if (std.mem.allEqual(u8, key, 0)) return error.KeyZero;
            for (out.bytes[0..out.count]) |*earlier| {
                if (std.mem.eql(u8, earlier, key)) return error.KeyDuplicate;
            }
            out.ids[out.count] = record[0];
            out.bytes[out.count] = key.*;
            out.count += 1;
        }
        assert(out.count >= 1 and out.count <= keys_max);
        assert(out.current() == file[0]);
    }

    /// The ID of the current key, the one new tokens are encrypted under.
    pub fn current(keys: *const Keys) u8 {
        assert(keys.count >= 1);
        assert(keys.count <= keys_max);
        return keys.ids[0];
    }

    /// The key with ID `id`, or null when the file holds none. Public only so the token
    /// module's own files can share it: nothing outside src/tokens/ may call it, and the key
    /// never leaves the module.
    pub fn find(keys: *const Keys, id: u8) ?*const [key_length]u8 {
        assert(keys.count <= keys_max);
        for (keys.ids[0..keys.count], keys.bytes[0..keys.count]) |candidate, *key| {
            if (candidate == id) return key;
        }
        return null;
    }

    /// Overwrites every key byte, so the keys can't outlive their use.
    pub fn wipe(keys: *Keys) void {
        assert(keys.count <= keys_max);
        std.crypto.secureZero(u8, std.mem.sliceAsBytes(&keys.bytes));
        keys.count = 0;
        assert(std.mem.allEqual(u8, std.mem.sliceAsBytes(&keys.bytes), 0));
    }
};

/// Reads and parses the key file at `path` into `out`. The read buffer is wiped before
/// this returns, whether or not the file was good; on an error `out` holds no key.
pub fn load(path: [:0]const u8, out: *Keys) LoadError!void {
    assert(path.len > 0);
    // No key from an earlier load is left in `out` if the file is refused.
    std.crypto.secureZero(u8, std.mem.sliceAsBytes(&out.bytes));
    out.ids = @splat(0);
    out.count = 0;
    var buffer: [read_buffer_size]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &buffer);
    const file = config.readPrivateFile(path, &buffer) catch |err| return switch (err) {
        error.ConfigUnavailable => error.KeyFileUnavailable,
        error.ConfigOwnerWrong => error.KeyFileOwnerWrong,
        error.ConfigWritableByOthers => error.KeyFileWritableByOthers,
        error.ConfigOpenToOthers => error.KeyFileReadableByOthers,
        error.ConfigReadFailed => error.KeyFileReadFailed,
        error.ConfigTooLarge => error.KeyFileTooLarge,
    };
    assert(file.len < buffer.len);
    try Keys.parse(file, out);
}

/// Test only: a key file of `count` records, key ID `first_id + i` filled with that ID.
pub fn testFile(comptime count: u8, first_id: u8) [record_size * count]u8 {
    comptime assert(builtin.is_test);
    comptime assert(count >= 1);
    var file: [record_size * count]u8 = undefined;
    for (0..count) |index| {
        const id: u8 = first_id +% @as(u8, @intCast(index));
        file[index * record_size] = id;
        @memset(file[index * record_size + 1 ..][0..key_length], id | 0x80);
    }
    return file;
}

test "keys: one and two keys parse, the first is current" {
    const one = testFile(1, 7);
    var keys: Keys = undefined;
    try Keys.parse(&one, &keys);
    try testing.expectEqual(@as(u8, 1), keys.count);
    try testing.expectEqual(@as(u8, 7), keys.current());
    try testing.expect(keys.find(8) == null);

    const two = testFile(2, 3);
    try Keys.parse(&two, &keys);
    try testing.expectEqual(@as(u8, 2), keys.count);
    try testing.expectEqual(@as(u8, 3), keys.current());
    try testing.expectEqualSlices(u8, two[record_size + 1 ..][0..key_length], keys.find(4).?);
    try testing.expect(keys.find(5) == null);
}

test "keys: each bad file has its own error" {
    var scratch: Keys = undefined;
    const three = testFile(3, 1);
    try testing.expectError(error.KeyFileEmpty, Keys.parse("", &scratch));
    try testing.expectError(error.KeySizeWrong, Keys.parse(three[0 .. record_size - 1], &scratch));
    try testing.expectError(error.KeySizeWrong, Keys.parse(three[0 .. record_size + 1], &scratch));
    try testing.expectError(error.KeySizeWrong, Keys.parse(three[0 .. 2 * record_size - 1], &scratch));
    try testing.expectError(error.KeysTooMany, Keys.parse(&three, &scratch));

    var duplicate = testFile(2, 1);
    duplicate[record_size] = 1;
    try testing.expectError(error.KeyIdDuplicate, Keys.parse(&duplicate, &scratch));

    var zero = testFile(2, 1);
    @memset(zero[record_size + 1 ..][0..key_length], 0);
    try testing.expectError(error.KeyZero, Keys.parse(&zero, &scratch));
    // A key with a single nonzero byte is a key.
    zero[2 * record_size - 1] = 1;
    try Keys.parse(&zero, &scratch);

    var same_bytes = testFile(2, 1);
    @memcpy(same_bytes[record_size + 1 ..][0..key_length], same_bytes[1..record_size]);
    try testing.expectError(error.KeyDuplicate, Keys.parse(&same_bytes, &scratch));
    // A refused file leaves no key behind, not even the first good record.
    try testing.expectEqual(@as(u8, 0), scratch.count);
    try testing.expect(std.mem.allEqual(u8, std.mem.sliceAsBytes(&scratch.bytes), 0));
}

test "keys: wipe leaves no key bytes and no keys" {
    const two = testFile(2, 1);
    var keys: Keys = undefined;
    try Keys.parse(&two, &keys);
    keys.wipe();
    try testing.expectEqual(@as(u8, 0), keys.count);
    try testing.expect(std.mem.allEqual(u8, std.mem.sliceAsBytes(&keys.bytes), 0));
    try testing.expect(keys.find(1) == null);
}

/// Test only: a memfd holding `bytes` with mode `mode`, named by its /proc/self/fd path.
const TestFile = struct {
    fd: linux.fd_t,
    path_bytes: [32:0]u8,

    fn init(bytes: []const u8, mode: linux.mode_t) !TestFile {
        const rc = linux.memfd_create("token-keys-test", linux.MFD.CLOEXEC);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        var file: TestFile = .{ .fd = @intCast(rc), .path_bytes = @splat(0) };
        errdefer _ = linux.close(file.fd);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmod(file.fd, mode)));
        if (bytes.len > 0) {
            const written = linux.write(file.fd, bytes.ptr, bytes.len);
            try testing.expectEqual(bytes.len, written);
        }
        _ = try std.fmt.bufPrint(&file.path_bytes, "/proc/self/fd/{d}", .{file.fd});
        return file;
    }

    fn path(file: *const TestFile) [:0]const u8 {
        return std.mem.sliceTo(&file.path_bytes, 0);
    }

    fn deinit(file: *TestFile) void {
        _ = linux.close(file.fd);
        file.* = undefined;
    }
};

test "keys: load reads a good file and maps each refusal to its own error" {
    const two = testFile(2, 9);
    var good = try TestFile.init(&two, 0o400);
    defer good.deinit();
    var keys: Keys = undefined;
    try load(good.path(), &keys);
    try testing.expectEqual(@as(u8, 9), keys.current());
    try testing.expect(keys.find(10) != null);

    try testing.expectError(error.KeyFileUnavailable, load("/nonexistent/token.key", &keys));
    var writable = try TestFile.init(&two, 0o620);
    defer writable.deinit();
    try testing.expectError(error.KeyFileWritableByOthers, load(writable.path(), &keys));
    var mine = try TestFile.init(&two, 0o600);
    defer mine.deinit();
    try load(mine.path(), &keys);
    try testing.expectEqual(@as(u8, 9), keys.current());
    for ([_]linux.mode_t{ 0o640, 0o604 }) |mode| {
        var readable = try TestFile.init(&two, mode);
        defer readable.deinit();
        try testing.expectError(error.KeyFileReadableByOthers, load(readable.path(), &keys));
        // A refused file leaves no key behind.
        try testing.expectEqual(@as(u8, 0), keys.count);
    }
    const large: [read_buffer_size]u8 = @splat(1);
    var too_large = try TestFile.init(&large, 0o400);
    defer too_large.deinit();
    try testing.expectError(error.KeyFileTooLarge, load(too_large.path(), &keys));
    var short = try TestFile.init(two[0 .. record_size - 1], 0o400);
    defer short.deinit();
    try testing.expectError(error.KeySizeWrong, load(short.path(), &keys));
    var empty = try TestFile.init("", 0o400);
    defer empty.deinit();
    try testing.expectError(error.KeyFileEmpty, load(empty.path(), &keys));
}
