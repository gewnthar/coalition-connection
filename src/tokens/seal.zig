//! Sealing and opening one token at a time with XChaCha20-Poly1305.
//!
//! A stored token keeps its associated-data version, its key ID, a fresh random 24-byte
//! nonce, its ciphertext (as long as the token) and the 16-byte tag. The associated data
//! is 11 bytes: the version (1), the key ID, the token kind and the character ID as a
//! little-endian u64. It binds each ciphertext to its row, so a ciphertext moved to another
//! character or kind, or a check value moved into a token row, fails to open.
//!
//! Nonces come from the I/O boundary's random bytes, so the simulator's seed replays them.
//! A stored row is outside data: every way it can be wrong is a named error, never a crash.
//! Plaintext buffers are wiped with `std.crypto.secureZero` when a caller is done with them
//! and whenever opening fails.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const testing = std.testing;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const keys_file = @import("keys.zig");
const Keys = keys_file.Keys;

const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;

pub const nonce_length: u32 = Aead.nonce_length;
pub const tag_length: u32 = Aead.tag_length;
pub const token_size_max: u32 = constants.token_size_max;

/// The one associated-data layout so far.
pub const version: u8 = 1;

/// Bytes of associated data: version, key ID, kind, character ID.
pub const associated_data_length: u32 = 11;

/// The character ID a check value carries: no character has ID 0.
pub const check_character_id: u64 = 0;

/// What a check value holds. Its contents only have to be fixed: opening it at all proves
/// the key is the one it was made under.
const check_plaintext = "coalition-connection token key check, version 1";

comptime {
    assert(nonce_length == 24);
    assert(tag_length == 16);
    assert(nonce_length <= constants.io_random_bytes_max);
    assert(check_plaintext.len <= token_size_max);
}

/// What a token is, written into its associated data.
pub const Kind = enum(u8) {
    /// A key's check value, stored once per key with character ID 0.
    check = 0,
    /// A character's ESI refresh token.
    esi_refresh = 1,
    /// A pilot's contact email address (src/users/contact.zig), bound to the user ID in
    /// place of a character ID, confirmed or pending alike.
    contact_address = 2,
    /// A person's Discord webhook (src/alerts/hook.zig), "id/token", bound to the user ID
    /// in place of a character ID.
    alert_hook = 3,
    /// A queued email asking a pilot to confirm their contact address (src/mail/). Each
    /// kind of queued email has a kind here of its own, from 16 up, bound to the user ID in
    /// place of a character ID, so a queued message never opens as a token or as another
    /// kind of message, and no token opens as a message.
    mail_contact_confirm = 16,
    /// A queued check-in email from leadership (src/admin/checkin.zig).
    mail_checkin = 17,
    /// A queued email of a person's alerts (src/alerts/mail.zig).
    mail_alerts = 18,
};

/// A token sealed under one key: what a row stores.
pub const Sealed = struct {
    version: u8,
    key_id: u8,
    nonce: [nonce_length]u8,
    tag: [tag_length]u8,
    ciphertext: [token_size_max]u8,
    len: u16,

    pub fn ciphertextSlice(sealed: *const Sealed) []const u8 {
        assert(sealed.len > 0);
        assert(sealed.len <= token_size_max);
        return sealed.ciphertext[0..sealed.len];
    }

    /// The row as storage hands it back, for opening.
    pub fn stored(sealed: *const Sealed) Stored {
        assert(sealed.version == version);
        assert(sealed.len > 0);
        return .{
            .version = sealed.version,
            .key_id = sealed.key_id,
            .nonce = &sealed.nonce,
            .tag = &sealed.tag,
            .ciphertext = sealed.ciphertextSlice(),
        };
    }
};

/// A row read back from storage. Outside data: every length is checked before use.
pub const Stored = struct {
    version: u8,
    key_id: u8,
    nonce: []const u8,
    tag: []const u8,
    ciphertext: []const u8,
};

/// One token in the clear, in a fixed buffer. Call `wipe` as soon as it has been used.
pub const Plain = struct {
    bytes: [token_size_max]u8 = @splat(0),
    len: u16 = 0,

    pub fn slice(plain: *const Plain) []const u8 {
        assert(plain.len <= token_size_max);
        return plain.bytes[0..plain.len];
    }

    pub fn wipe(plain: *Plain) void {
        assert(plain.len <= token_size_max);
        std.crypto.secureZero(u8, &plain.bytes);
        plain.len = 0;
        assert(std.mem.allEqual(u8, &plain.bytes, 0));
    }
};

pub const SealError = io.RandomError || error{
    /// An empty token: nothing a login returns.
    TokenEmpty,
    /// A token longer than `token_size_max`.
    TokenTooLong,
};

pub const OpenError = error{
    /// The row's associated-data version is not one this build knows.
    VersionUnknown,
    /// The row names a key the key file doesn't hold.
    KeyUnknown,
    /// The stored nonce is not 24 bytes.
    NonceLengthWrong,
    /// The stored tag is not 16 bytes.
    TagLengthWrong,
    /// The stored ciphertext is empty or longer than `token_size_max`.
    CiphertextLengthWrong,
    /// The tag doesn't match: the row was changed, moved to another character or kind, or
    /// sealed under a different key with the same ID.
    AuthenticationFailed,
};

pub const ResealError = OpenError || SealError;

/// Seals `token` of `kind` for `character_id` under the current key, with a nonce drawn
/// from `io_instance`. `kind` is never `check`: check values go through `sealCheck`.
pub fn seal(
    comptime IO: type,
    io_instance: *IO,
    keys: *const Keys,
    kind: Kind,
    character_id: u64,
    token: []const u8,
    out: *Sealed,
) SealError!void {
    assert(kind != .check);
    assert(character_id != check_character_id);
    return sealUnder(IO, io_instance, keys, keys.current(), kind, character_id, token, out);
}

/// Makes the check value for the key `key_id`, which the key file must hold. Only key
/// generation calls this: the startup check on a fresh install's first start
/// (check.zig), and the rotation step for the key it adds.
pub fn sealCheck(comptime IO: type, io_instance: *IO, keys: *const Keys, key_id: u8, out: *Sealed) SealError!void {
    assert(keys.find(key_id) != null);
    try sealUnder(IO, io_instance, keys, key_id, .check, check_character_id, check_plaintext, out);
    assert(out.key_id == key_id);
}

/// Opens the check value `stored` and confirms it holds what `sealCheck` wrote. Any
/// difference is `error.AuthenticationFailed`.
pub fn openCheck(keys: *const Keys, stored: Stored) OpenError!void {
    assert(keys.count >= 1);
    assert(keys.count <= keys_file.keys_max);
    var plain: Plain = .{};
    defer plain.wipe();
    try open(keys, stored, .check, check_character_id, &plain);
    if (!std.mem.eql(u8, plain.slice(), check_plaintext)) return error.AuthenticationFailed;
}

fn sealUnder(
    comptime IO: type,
    io_instance: *IO,
    keys: *const Keys,
    key_id: u8,
    kind: Kind,
    character_id: u64,
    token: []const u8,
    out: *Sealed,
) SealError!void {
    assert(keys.count >= 1);
    assert(keys.find(key_id) != null);
    if (token.len == 0) return error.TokenEmpty;
    if (token.len > token_size_max) return error.TokenTooLong;
    out.* = .{
        .version = version,
        .key_id = key_id,
        .nonce = undefined,
        .tag = undefined,
        .ciphertext = @splat(0),
        .len = @intCast(token.len),
    };
    try sealParts(IO, io_instance, keys, key_id, kind, character_id, token, &out.nonce, &out.tag, out.ciphertext[0..token.len]);
}

/// Seals `plaintext` of `kind` for `subject_id` under the current key into caller-owned
/// parts, for values longer than a token (a queued email, src/mail/). `ciphertext` is as
/// long as `plaintext`. Returns the key ID it sealed under. Token kinds go through `seal`.
pub fn sealBytes(
    comptime IO: type,
    io_instance: *IO,
    keys: *const Keys,
    kind: Kind,
    subject_id: u64,
    plaintext: []const u8,
    nonce: *[nonce_length]u8,
    tag: *[tag_length]u8,
    ciphertext: []u8,
) SealError!u8 {
    assert(kind != .check and kind != .esi_refresh);
    assert(ciphertext.len == plaintext.len);
    if (plaintext.len == 0) return error.TokenEmpty;
    const key_id = keys.current();
    try sealParts(IO, io_instance, keys, key_id, kind, subject_id, plaintext, nonce, tag, ciphertext);
    assert(keys.find(key_id) != null);
    return key_id;
}

fn sealParts(
    comptime IO: type,
    io_instance: *IO,
    keys: *const Keys,
    key_id: u8,
    kind: Kind,
    subject_id: u64,
    plaintext: []const u8,
    nonce: *[nonce_length]u8,
    tag: *[tag_length]u8,
    ciphertext: []u8,
) SealError!void {
    assert(plaintext.len > 0 and ciphertext.len == plaintext.len);
    assert(keys.find(key_id) != null);
    const key = keys.find(key_id).?;
    try io_instance.randomBytes(nonce);
    const ad = associatedData(keys, version, key_id, kind, subject_id);
    Aead.encrypt(ciphertext, tag, plaintext, &ad, nonce.*, key.*);
}

/// Opens `stored` as a token of `kind` for `character_id` into `out`. On any error `out`
/// is wiped and empty.
pub fn open(keys: *const Keys, stored: Stored, kind: Kind, character_id: u64, out: *Plain) OpenError!void {
    assert(keys.count >= 1);
    assert(keys.count <= keys_file.keys_max);
    // Wiped first, so no byte of an earlier token survives past this token's length.
    out.wipe();
    errdefer out.wipe();
    const len = try openBytes(keys, stored, kind, character_id, &out.bytes);
    out.len = @intCast(len);
}

/// Opens `stored` as a value of `kind` for `subject_id` into `out`, returning its length;
/// a ciphertext longer than `out` is `error.CiphertextLengthWrong`. On any error the part
/// of `out` that decryption may have written is wiped.
pub fn openBytes(keys: *const Keys, stored: Stored, kind: Kind, subject_id: u64, out: []u8) OpenError!u32 {
    assert(keys.count >= 1);
    assert(out.len > 0 and out.len <= std.math.maxInt(u32));
    if (stored.version != version) return error.VersionUnknown;
    const key = keys.find(stored.key_id) orelse return error.KeyUnknown;
    if (stored.nonce.len != nonce_length) return error.NonceLengthWrong;
    if (stored.tag.len != tag_length) return error.TagLengthWrong;
    const len = stored.ciphertext.len;
    if (len == 0 or len > out.len) return error.CiphertextLengthWrong;

    const ad = associatedData(keys, stored.version, stored.key_id, kind, subject_id);
    Aead.decrypt(
        out[0..len],
        stored.ciphertext,
        stored.tag[0..tag_length].*,
        &ad,
        stored.nonce[0..nonce_length].*,
        key.*,
    ) catch {
        std.crypto.secureZero(u8, out[0..len]);
        return error.AuthenticationFailed;
    };
    assert(len <= out.len);
    return @intCast(len);
}

/// Opens `stored` under whichever key it names and seals it again under the current key:
/// one row's step of the re-encrypt sweep. The plaintext is wiped before this returns.
pub fn reseal(
    comptime IO: type,
    io_instance: *IO,
    keys: *const Keys,
    stored: Stored,
    kind: Kind,
    character_id: u64,
    out: *Sealed,
) ResealError!void {
    assert(kind != .check);
    var plain: Plain = .{};
    defer plain.wipe();
    try open(keys, stored, kind, character_id, &plain);
    try seal(IO, io_instance, keys, kind, character_id, plain.slice(), out);
    assert(out.key_id == keys.current());
}

/// The 11 bytes that bind a ciphertext to its row.
/// Called only once the version is known and the key ID is one `keys` holds.
fn associatedData(keys: *const Keys, row_version: u8, key_id: u8, kind: Kind, character_id: u64) [associated_data_length]u8 {
    assert(row_version == version);
    assert(keys.find(key_id) != null);
    var ad: [associated_data_length]u8 = undefined;
    ad[0] = row_version;
    ad[1] = key_id;
    ad[2] = @backingInt(kind);
    std.mem.writeInt(u64, ad[3..11], character_id, .little);
    return ad;
}

/// Test only: random bytes from a seeded generator, through the boundary's method.
const TestRandom = struct {
    prng: std.Random.DefaultPrng,
    draws: u32 = 0,
    fail: bool = false,

    fn init(seed: u64) TestRandom {
        comptime assert(builtin.is_test);
        return .{ .prng = .init(seed) };
    }

    pub fn randomBytes(self: *TestRandom, buffer: []u8) io.RandomError!void {
        assert(buffer.len > 0 and buffer.len <= constants.io_random_bytes_max);
        if (self.fail) return error.RandomUnavailable;
        self.prng.random().bytes(buffer);
        self.draws += 1;
    }
};

const character: u64 = 2112345678;
const token_text = "opaque-refresh-token-0123456789";

fn testKeys(comptime count: u8, first_id: u8, out: *Keys) !void {
    const file = keys_file.testFile(count, first_id);
    try Keys.parse(&file, out);
}

test "seal: a token opens again under the same key, kind and character" {
    var keys: Keys = undefined;
    try testKeys(1, 1, &keys);
    var random = TestRandom.init(1);
    var sealed: Sealed = undefined;
    try seal(TestRandom, &random, &keys, .esi_refresh, character, token_text, &sealed);
    try testing.expectEqual(@as(u8, 1), sealed.key_id);
    try testing.expectEqual(@as(u32, 1), random.draws);
    try testing.expect(!std.mem.eql(u8, sealed.ciphertextSlice(), token_text));

    var plain: Plain = .{};
    try open(&keys, sealed.stored(), .esi_refresh, character, &plain);
    try testing.expectEqualStrings(token_text, plain.slice());
    plain.wipe();
    try testing.expectEqual(@as(u16, 0), plain.len);
    try testing.expect(std.mem.allEqual(u8, &plain.bytes, 0));
}

test "seal: empty and oversized tokens, and a failed random draw, are refused" {
    var keys: Keys = undefined;
    try testKeys(1, 1, &keys);
    var random = TestRandom.init(2);
    var sealed: Sealed = undefined;
    const longest: [token_size_max + 1]u8 = @splat('t');
    try testing.expectError(error.TokenEmpty, seal(TestRandom, &random, &keys, .esi_refresh, character, "", &sealed));
    try testing.expectError(error.TokenTooLong, seal(TestRandom, &random, &keys, .esi_refresh, character, &longest, &sealed));
    try seal(TestRandom, &random, &keys, .esi_refresh, character, longest[0..token_size_max], &sealed);
    try testing.expectEqual(@as(u16, token_size_max), sealed.len);
    random.fail = true;
    try testing.expectError(error.RandomUnavailable, seal(TestRandom, &random, &keys, .esi_refresh, character, "t", &sealed));
}

test "seal: each bad stored row has its own error, and the output is wiped" {
    var keys: Keys = undefined;
    try testKeys(1, 1, &keys);
    var random = TestRandom.init(3);
    var sealed: Sealed = undefined;
    try seal(TestRandom, &random, &keys, .esi_refresh, character, token_text, &sealed);
    const good = sealed.stored();
    const too_long: [token_size_max + 1]u8 = @splat(0);
    const Case = struct { row: Stored, expected: OpenError };
    var cases = [_]Case{
        .{ .row = good, .expected = error.VersionUnknown },
        .{ .row = good, .expected = error.KeyUnknown },
        .{ .row = good, .expected = error.NonceLengthWrong },
        .{ .row = good, .expected = error.TagLengthWrong },
        .{ .row = good, .expected = error.CiphertextLengthWrong },
        .{ .row = good, .expected = error.CiphertextLengthWrong },
    };
    cases[0].row.version = 2;
    cases[1].row.key_id = 2;
    cases[2].row.nonce = good.nonce[0 .. nonce_length - 1];
    cases[3].row.tag = good.tag[0 .. tag_length - 1];
    cases[4].row.ciphertext = good.ciphertext[0..0];
    cases[5].row.ciphertext = &too_long;
    for (cases) |case| {
        var plain: Plain = .{};
        plain.len = 3;
        @memset(&plain.bytes, 'x');
        try testing.expectError(case.expected, open(&keys, case.row, .esi_refresh, character, &plain));
        try testing.expectEqual(@as(u16, 0), plain.len);
        try testing.expect(std.mem.allEqual(u8, &plain.bytes, 0));
    }
}

test "seal: a tampered row, a wrong key, another character or another kind fails to open" {
    var keys: Keys = undefined;
    try testKeys(1, 1, &keys);
    var random = TestRandom.init(4);
    var sealed: Sealed = undefined;
    try seal(TestRandom, &random, &keys, .esi_refresh, character, token_text, &sealed);
    var plain: Plain = .{};

    var tampered = sealed;
    tampered.ciphertext[0] ^= 1;
    try testing.expectError(error.AuthenticationFailed, open(&keys, tampered.stored(), .esi_refresh, character, &plain));
    // A failed tag check leaves nothing of the attempted decryption behind.
    try testing.expectEqual(@as(u16, 0), plain.len);
    try testing.expect(std.mem.allEqual(u8, &plain.bytes, 0));
    tampered = sealed;
    tampered.tag[15] ^= 0x80;
    try testing.expectError(error.AuthenticationFailed, open(&keys, tampered.stored(), .esi_refresh, character, &plain));
    tampered = sealed;
    tampered.nonce[0] ^= 1;
    try testing.expectError(error.AuthenticationFailed, open(&keys, tampered.stored(), .esi_refresh, character, &plain));

    // The same key ID with different key bytes: a wrong key file.
    var wrong = keys;
    wrong.bytes[0][0] ^= 1;
    try testing.expectError(error.AuthenticationFailed, open(&wrong, sealed.stored(), .esi_refresh, character, &plain));
    try testing.expectError(error.AuthenticationFailed, open(&keys, sealed.stored(), .esi_refresh, character + 1, &plain));
    // A high byte too, so all eight bytes of the ID are bound.
    try testing.expectError(error.AuthenticationFailed, open(&keys, sealed.stored(), .esi_refresh, character ^ (1 << 56), &plain));
    try testing.expectError(error.AuthenticationFailed, open(&keys, sealed.stored(), .check, character, &plain));
    try testing.expectEqual(@as(u16, 0), plain.len);
}

test "seal: rotation opens rows under the previous key and reseals them under the current one" {
    var old_keys: Keys = undefined;
    try testKeys(1, 1, &old_keys);
    var random = TestRandom.init(5);
    var old_row: Sealed = undefined;
    try seal(TestRandom, &random, &old_keys, .esi_refresh, character, token_text, &old_row);

    // Key 2 is added as current; key 1 stays as the previous key.
    const rotated_file = keys_file.testFile(2, 1);
    var rotated: Keys = undefined;
    try Keys.parse(&rotated_file, &rotated);
    std.mem.swap(u8, &rotated.ids[0], &rotated.ids[1]);
    std.mem.swap([keys_file.key_length]u8, &rotated.bytes[0], &rotated.bytes[1]);
    try testing.expectEqual(@as(u8, 2), rotated.current());

    var plain: Plain = .{};
    try open(&rotated, old_row.stored(), .esi_refresh, character, &plain);
    try testing.expectEqualStrings(token_text, plain.slice());
    plain.wipe();

    var new_row: Sealed = undefined;
    try reseal(TestRandom, &random, &rotated, old_row.stored(), .esi_refresh, character, &new_row);
    try testing.expectEqual(@as(u8, 2), new_row.key_id);

    // Key 1 retired: the old row's key is unknown, the resealed row still opens.
    var retired = rotated;
    retired.count = 1;
    try testing.expectError(error.KeyUnknown, open(&retired, old_row.stored(), .esi_refresh, character, &plain));
    try testing.expectError(error.KeyUnknown, reseal(TestRandom, &random, &retired, old_row.stored(), .esi_refresh, character, &new_row));
    try open(&retired, new_row.stored(), .esi_refresh, character, &plain);
    try testing.expectEqualStrings(token_text, plain.slice());
    plain.wipe();
}

test "seal: a check value opens only as a check value of its own key" {
    var keys: Keys = undefined;
    try testKeys(2, 1, &keys);
    var random = TestRandom.init(6);
    var check: Sealed = undefined;
    try sealCheck(TestRandom, &random, &keys, 2, &check);
    try testing.expectEqual(@as(u8, 2), check.key_id);
    try openCheck(&keys, check.stored());

    // A check row copied into a token row fails to open as a token.
    var plain: Plain = .{};
    try testing.expectError(error.AuthenticationFailed, open(&keys, check.stored(), .esi_refresh, character, &plain));
    try testing.expectError(error.AuthenticationFailed, open(&keys, check.stored(), .esi_refresh, check_character_id, &plain));
    // A token row copied into a check row fails as a check.
    var token_row: Sealed = undefined;
    try seal(TestRandom, &random, &keys, .esi_refresh, character, check_plaintext, &token_row);
    try testing.expectError(error.AuthenticationFailed, openCheck(&keys, token_row.stored()));
    // A check row that opens but holds other bytes fails as a check.
    var other: Sealed = undefined;
    try sealUnder(TestRandom, &random, &keys, 2, .check, check_character_id, "not the check text", &other);
    try testing.expectError(error.AuthenticationFailed, openCheck(&keys, other.stored()));
    // A check value under the wrong key bytes fails.
    var wrong = keys;
    wrong.bytes[1][31] ^= 1;
    try testing.expectError(error.AuthenticationFailed, openCheck(&wrong, check.stored()));
}

test "seal: the same seed draws the same nonces; random rows never open" {
    var keys: Keys = undefined;
    try testKeys(1, 1, &keys);
    var first = TestRandom.init(7);
    var second = TestRandom.init(7);
    var a: Sealed = undefined;
    var b: Sealed = undefined;
    try seal(TestRandom, &first, &keys, .esi_refresh, character, token_text, &a);
    try seal(TestRandom, &second, &keys, .esi_refresh, character, token_text, &b);
    try testing.expectEqualSlices(u8, &a.nonce, &b.nonce);
    try seal(TestRandom, &first, &keys, .esi_refresh, character, token_text, &b);
    try testing.expect(!std.mem.eql(u8, &a.nonce, &b.nonce));

    var prng: std.Random.DefaultPrng = .init(8);
    const random = prng.random();
    var row_bytes: [nonce_length + tag_length + 64]u8 = undefined;
    var plain: Plain = .{};
    for (0..1000) |_| {
        random.bytes(&row_bytes);
        const len = random.intRangeAtMost(u32, 1, 64);
        const row: Stored = .{
            .version = version,
            .key_id = 1,
            .nonce = row_bytes[0..nonce_length],
            .tag = row_bytes[nonce_length..][0..tag_length],
            .ciphertext = row_bytes[nonce_length + tag_length ..][0..len],
        };
        try testing.expectError(error.AuthenticationFailed, open(&keys, row, .esi_refresh, character, &plain));
    }
}

test "seal: a row moved to another key ID fails to open, even with the same key bytes" {
    // Built by hand: the key file refuses two IDs with the same bytes, but the binding of
    // the key ID mustn't rest on that alone.
    var keys: Keys = undefined;
    try testKeys(2, 1, &keys);
    keys.bytes[1] = keys.bytes[0];
    var random = TestRandom.init(9);
    var sealed: Sealed = undefined;
    try seal(TestRandom, &random, &keys, .esi_refresh, character, token_text, &sealed);
    var plain: Plain = .{};
    try open(&keys, sealed.stored(), .esi_refresh, character, &plain);
    plain.wipe();
    var moved = sealed.stored();
    moved.key_id = 2;
    try testing.expectError(error.AuthenticationFailed, open(&keys, moved, .esi_refresh, character, &plain));
}

test "seal: opening a short token after a long one leaves none of the long one" {
    var keys: Keys = undefined;
    try testKeys(1, 1, &keys);
    var random = TestRandom.init(10);
    var long: Sealed = undefined;
    var short: Sealed = undefined;
    const long_text: [64]u8 = @splat('L');
    try seal(TestRandom, &random, &keys, .esi_refresh, character, &long_text, &long);
    try seal(TestRandom, &random, &keys, .esi_refresh, character, "s", &short);
    var plain: Plain = .{};
    try open(&keys, long.stored(), .esi_refresh, character, &plain);
    try open(&keys, short.stored(), .esi_refresh, character, &plain);
    try testing.expectEqualStrings("s", plain.slice());
    try testing.expect(std.mem.allEqual(u8, plain.bytes[1..], 0));
    plain.wipe();
}
