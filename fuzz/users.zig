//! Fuzz target for reading a character's row back from Postgres (`cc.users.decodeStored`).
//!
//! Each iteration draws the row's two fields as `query.Row.field` would hand them over and
//! checks the answer against a model that knows the rules from the doc comments: the user
//! field is exactly eight bytes, a big-endian int8 above zero; the owner hash is 1 to
//! `sso_owner_hash_size_max` bytes of printable ASCII without a space; and the user is
//! checked first. The model reads the integer with its own shifts, never with the
//! parser's call. Fields come as:
//!
//!   - a user: null, eight bytes near 0, 1, the largest int8 or negative, anywhere, or a
//!     field of another length;
//!   - an owner hash: null, a valid one at any length up to one past the limit, one with a
//!     byte swapped for any byte value, or random bytes.
//!
//! The run fails with `error.LimitMissed` unless it reached an accepted row, the largest
//! user and owner hash accepted, and each refusal: a null, short, zero and negative user,
//! and a null, empty, too long and bad-byte owner hash, with the user refused while the
//! owner hash was bad too. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const users = cc.users;

pub const Error = error{ Mismatch, LimitMissed };

const hash_max: u32 = cc.constants.sso_owner_hash_size_max;
/// Owner hashes run one byte past the limit, so the length bound is crossed.
const field_max: u32 = hash_max + 1;
const hash_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=";

comptime {
    // drawUser writes eight bytes and draws lengths up to nine.
    assert(field_max >= 9);
}

const Counts = struct {
    iterations: u32 = 0,
    accepted: u32 = 0,
    largest_user: u32 = 0,
    longest_hash: u32 = 0,
    user_null: u32 = 0,
    user_length: u32 = 0,
    user_zero: u32 = 0,
    user_negative: u32 = 0,
    hash_null: u32 = 0,
    hash_empty: u32 = 0,
    hash_long: u32 = 0,
    hash_byte: u32 = 0,
    both_bad: u32 = 0,
};

const Field = struct {
    bytes: [field_max]u8 = undefined,
    len: u32 = 0,
    present: bool = true,

    fn slice(field: *const Field) ?[]const u8 {
        assert(field.len <= field_max);
        assert(field.present or field.len == 0);
        return if (field.present) field.bytes[0..field.len] else null;
    }
};

/// The user the model reads from `field`, or null when the row must be refused for it.
fn modelUser(field: ?[]const u8) ?u64 {
    const bytes = field orelse return null;
    if (bytes.len != 8) return null;
    var value: u64 = 0;
    for (bytes) |byte| value = (value << 8) | byte;
    // The top bit is int8's sign: a negative value, or zero, is no user.
    if (value == 0 or (value >> 63) != 0) return null;
    return value;
}

/// Whether the model takes `field` as an owner hash.
fn modelHash(field: ?[]const u8) bool {
    const bytes = field orelse return false;
    if (bytes.len == 0 or bytes.len > hash_max) return false;
    for (bytes) |byte| {
        if (byte < '!' or byte > '~') return false;
    }
    return true;
}

fn drawUser(random: std.Random, field: *Field) void {
    assert(field.len == 0);
    const choice = random.uintLessThan(u8, 6);
    if (choice == 0) {
        field.present = false;
        return;
    }
    const value: u64 = switch (choice) {
        1 => random.uintAtMost(u64, 2),
        2 => std.math.maxInt(i64) - random.uintAtMost(u64, 1),
        3 => (@as(u64, 1) << 63) | random.int(u64),
        else => random.int(u64),
    };
    std.mem.writeInt(u64, field.bytes[0..8], value, .big);
    // Now and then a field of another length: cut short or one byte long.
    field.len = if (random.uintLessThan(u8, 8) == 0) random.uintAtMost(u32, 9) else 8;
    assert(field.len <= 9);
}

fn drawHash(random: std.Random, field: *Field) void {
    assert(field.len == 0);
    const choice = random.uintLessThan(u8, 5);
    if (choice == 0) {
        field.present = false;
        return;
    }
    field.len = if (random.boolean()) random.uintAtMost(u32, field_max) else hash_max;
    var index: u32 = 0;
    while (index < field.len) : (index += 1) {
        field.bytes[index] = if (choice == 4) random.int(u8) else hash_alphabet[random.uintLessThan(u32, hash_alphabet.len)];
    }
    if (choice == 3 and field.len > 0) field.bytes[random.uintLessThan(u32, field.len)] = random.int(u8);
    assert(field.len <= field_max);
}

fn countRefusal(counts: *Counts, user: ?[]const u8, hash: ?[]const u8) void {
    const user_bad = modelUser(user) == null;
    // Only a refused row is counted, and a row is refused for one field or both.
    assert(user_bad or !modelHash(hash));
    if (user == null) counts.user_null += 1 else if (user.?.len != 8) counts.user_length += 1 else if (user_bad) {
        if (std.mem.readInt(i64, user.?[0..8], .big) == 0) counts.user_zero += 1 else counts.user_negative += 1;
    }
    if (hash == null) counts.hash_null += 1 else if (hash.?.len == 0) counts.hash_empty += 1 else if (hash.?.len > hash_max) {
        counts.hash_long += 1;
    } else if (!modelHash(hash)) counts.hash_byte += 1;
    if (user_bad and !modelHash(hash)) counts.both_bad += 1;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    var user: Field = .{};
    var hash: Field = .{};
    drawUser(random, &user);
    drawHash(random, &hash);
    const want_user = modelUser(user.slice());
    const want_hash = modelHash(hash.slice());
    const got = users.decodeStored(user.slice(), hash.slice()) catch |err| {
        const want_error: users.Error = if (want_user == null) error.UserIdInvalid else error.OwnerHashInvalid;
        if (want_user != null and want_hash) return error.Mismatch;
        if (err != want_error) return error.Mismatch;
        countRefusal(counts, user.slice(), hash.slice());
        return;
    };
    if (want_user == null or !want_hash) return error.Mismatch;
    if (got.user != want_user.? or !std.mem.eql(u8, got.ownerHashSlice(), hash.slice().?)) return error.Mismatch;
    counts.accepted += 1;
    if (got.user == std.math.maxInt(i64)) counts.largest_user += 1;
    if (hash.len == hash_max) counts.longest_hash += 1;
}

fn reachedAll(counts: *const Counts) bool {
    return counts.accepted > 0 and counts.largest_user > 0 and counts.longest_hash > 0 and
        counts.user_null > 0 and counts.user_length > 0 and counts.user_zero > 0 and
        counts.user_negative > 0 and counts.hash_null > 0 and counts.hash_empty > 0 and
        counts.hash_long > 0 and counts.hash_byte > 0 and counts.both_bad > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x05e2_5000_05e2_5000);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz users: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz users: seed={d} accepted={d} largest user={d} longest hash={d} user null={d} length={d} zero={d} negative={d} hash null={d} empty={d} long={d} byte={d} both={d}\n", .{
        seed,               counts.accepted,  counts.largest_user,  counts.longest_hash, counts.user_null,
        counts.user_length, counts.user_zero, counts.user_negative, counts.hash_null,    counts.hash_empty,
        counts.hash_long,   counts.hash_byte, counts.both_bad,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
