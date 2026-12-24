//! Token rows: the schema that keeps sealed tokens and each key's check value, the
//! statements that read and write them, and the checks on every row read back.
//!
//! Job:
//!   Own migration 2. `token_key_checks` holds one check value per key ID (seal.zig's
//!   `sealCheck`), so a key file that doesn't match the database is seen at startup instead
//!   of as tokens that won't open. `esi_tokens` holds a character's sealed refresh token,
//!   one per character, and goes with the character's row (ON DELETE CASCADE). Like
//!   pg/query.zig, nothing here does I/O: callers run each statement through the pool.
//!
//! Inputs:
//!   Sealed tokens to write; the fields of the rows `KeysInUse`, `Checks` and `SweepBatch`
//!   return (untrusted: read back from Postgres, so parsed with named errors).
//!
//! Outputs:
//!   Each statement's parameters, and each row as seal.zig's `Stored`, whose slices point
//!   into the row's fields and are valid only while the row is.
//!
//! Limits (src/constants.zig):
//!   token_size_max (the longest ciphertext a row may hold), token_sweep_rows_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const seal = @import("seal.zig");

pub const sweep_rows_max: u32 = constants.token_sweep_rows_max;

comptime {
    assert(seal.token_size_max == constants.token_size_max);
    assert(sweep_rows_max > 0 and sweep_rows_max <= 1000);
}

/// Migration 2: key check values, and pilots' sealed refresh tokens.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE token_key_checks (
    \\    key_id int2 PRIMARY KEY CHECK (key_id BETWEEN 0 AND 255),
    \\    version int2 NOT NULL,
    \\    nonce bytea NOT NULL CHECK (octet_length(nonce) = {d}),
    \\    tag bytea NOT NULL CHECK (octet_length(tag) = {d}),
    \\    ciphertext bytea NOT NULL CHECK (octet_length(ciphertext) BETWEEN 1 AND {d})
    \\);
    \\CREATE TABLE esi_tokens (
    \\    character_id int8 PRIMARY KEY REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    version int2 NOT NULL,
    \\    key_id int2 NOT NULL CHECK (key_id BETWEEN 0 AND 255),
    \\    nonce bytea NOT NULL CHECK (octet_length(nonce) = {d}),
    \\    tag bytea NOT NULL CHECK (octet_length(tag) = {d}),
    \\    ciphertext bytea NOT NULL CHECK (octet_length(ciphertext) BETWEEN 1 AND {d}),
    \\    stored_at timestamptz NOT NULL DEFAULT now()
    \\);
    \\CREATE INDEX esi_tokens_by_key ON esi_tokens (key_id)
, .{
    seal.nonce_length, seal.tag_length, seal.token_size_max,
    seal.nonce_length, seal.tag_length, seal.token_size_max,
});

/// Every key ID some token row, queued email (src/mail/queue.zig) or contact address
/// (src/users/contact.zig) is sealed under: at most 256, one per int2 the tables take,
/// since UNION drops repeats. An email past its give-up time is never opened again, only
/// deleted, so its key doesn't count; nor does a pending address whose link has ended.
pub const KeysInUse = query.Statement(
    "SELECT DISTINCT key_id FROM esi_tokens UNION SELECT key_id FROM mail_queue WHERE give_up_at > now() " ++
        "UNION SELECT confirmed_key_id FROM contact_addresses WHERE confirmed_key_id IS NOT NULL " ++
        "UNION SELECT pending_key_id FROM contact_addresses WHERE pending_ends_at > now()",
    &.{},
    &.{.int2},
);

/// Every key's check value: at most 256 rows, one per key ID. The columns are in
/// `decodeSealed`'s order.
pub const Checks = query.Statement(
    "SELECT version, key_id, nonce, tag, ciphertext FROM token_key_checks",
    &.{},
    &.{ .int2, .int2, .bytea, .bytea, .bytea },
);

/// A key's check value, unless the key already has one. Returns the key ID when it wrote
/// the row, and no row when one was there.
pub const InsertCheck = query.Statement(
    "INSERT INTO token_key_checks (key_id, version, nonce, tag, ciphertext) " ++
        "VALUES ($1, $2, $3, $4, $5) ON CONFLICT (key_id) DO NOTHING RETURNING key_id",
    &.{ .int2, .int2, .bytea, .bytea, .bytea },
    &.{.int2},
);

/// A character's refresh token, sealed, with the scopes it holds ($7): a new row, or one
/// that replaces the row there only when the new token holds every scope the stored one
/// does, so a login that granted less never replaces a fuller token. A token stored writes
/// its audit entry (actor and subject $8, detail $9) in the same statement. Returns the
/// character's ID when the token was stored, and no row when the stored one was kept.
pub const Store = query.Statement(
    "WITH stored AS (INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes) " ++
        "VALUES ($1, $2, $3, $4, $5, $6, $7) ON CONFLICT (character_id) DO UPDATE SET " ++
        "version = EXCLUDED.version, key_id = EXCLUDED.key_id, nonce = EXCLUDED.nonce, " ++
        "tag = EXCLUDED.tag, ciphertext = EXCLUDED.ciphertext, scopes = EXCLUDED.scopes, stored_at = now() " ++
        "WHERE esi_tokens.scopes & EXCLUDED.scopes = esi_tokens.scopes RETURNING character_id), " ++
        "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT $8, '" ++ granted_action ++ "', $8, $9 FROM stored RETURNING id) " ++
        "SELECT character_id FROM stored",
    &.{ .int8, .int2, .int2, .bytea, .bytea, .bytea, .int8, .int8, .text },
    &.{.int8},
);

/// The audit action a stored token logs.
pub const granted_action = "access.granted";

/// A character's token, deleted at its pilot's asking ($2, who must hold the character),
/// with its audit entry (detail $3). Returns the character's ID when a token went.
pub const Remove = query.Statement(
    "WITH gone AS (DELETE FROM esi_tokens t USING characters c WHERE t.character_id = $1 " ++
        "AND c.character_id = t.character_id AND c.user_id = $2 RETURNING t.character_id), " ++
        "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT $2, '" ++ removed_action ++ "', $2, $3 FROM gone RETURNING id) " ++
        "SELECT character_id FROM gone",
    &.{ .int8, .int8, .text },
    &.{.int8},
);

/// The audit action a removed token logs.
pub const removed_action = "access.removed";

/// Up to `sweep_rows_max` token rows sealed under the previous key ($1), after character
/// $2, in character order: the sweep's cursor, so a row that doesn't open is passed once
/// and never read again ahead of the rest.
pub const SweepBatch = query.Statement(
    std.fmt.comptimePrint(
        "SELECT character_id, version, key_id, nonce, tag, ciphertext FROM esi_tokens " ++
            "WHERE key_id = $1 AND character_id > $2 ORDER BY character_id LIMIT {d}",
        .{sweep_rows_max},
    ),
    &.{ .int2, .int8 },
    &.{ .int8, .int2, .int2, .bytea, .bytea, .bytea },
);

/// One swept row, resealed, written only while the row still holds the nonce it was read
/// with ($7), so a token stored since the read is never overwritten with the old one.
/// Returns the character's ID when the row moved.
pub const Reseal = query.Statement(
    "UPDATE esi_tokens SET version = $2, key_id = $3, nonce = $4, tag = $5, ciphertext = $6 " ++
        "WHERE character_id = $1 AND nonce = $7 RETURNING character_id",
    &.{ .int8, .int2, .int2, .bytea, .bytea, .bytea, .bytea },
    &.{.int8},
);

/// Which sealed address of `contact_addresses` (src/users/contact.zig) a contact sweep
/// statement reads or writes: the confirmed one or the pending one.
pub const AddressColumn = enum(u8) { confirmed, pending };

/// Up to `sweep_rows_max` contact addresses in `column` sealed under the previous key
/// ($1), after user $2, in user order: the same cursor as `SweepBatch`, by user.
pub fn ContactSweepBatch(comptime column: AddressColumn) type {
    const p = @tagName(column);
    return query.Statement(
        std.fmt.comptimePrint(
            "SELECT user_id, {s}_version, {s}_key_id, {s}_nonce, {s}_tag, {s}_ciphertext FROM contact_addresses " ++
                "WHERE {s}_key_id = $1 AND user_id > $2 ORDER BY user_id LIMIT {d}",
            .{ p, p, p, p, p, p, sweep_rows_max },
        ),
        &.{ .int2, .int8 },
        &.{ .int8, .int2, .int2, .bytea, .bytea, .bytea },
    );
}

/// One swept contact address, resealed, written only while `column` still holds the
/// nonce it was read with ($7), so an address set, confirmed or removed since the read is
/// never overwritten with the old one. Returns the user's ID when the address moved.
pub fn ContactReseal(comptime column: AddressColumn) type {
    const p = @tagName(column);
    return query.Statement(
        std.fmt.comptimePrint(
            "UPDATE contact_addresses SET {s}_version = $2, {s}_key_id = $3, {s}_nonce = $4, {s}_tag = $5, " ++
                "{s}_ciphertext = $6 WHERE user_id = $1 AND {s}_nonce = $7 RETURNING user_id",
            .{ p, p, p, p, p, p },
        ),
        &.{ .int8, .int2, .int2, .bytea, .bytea, .bytea, .bytea },
        &.{.int8},
    );
}

comptime {
    // One set of parameters serves every reseal: `resealParameters` writes them all.
    assert(ContactReseal(.confirmed).Parameters == Reseal.Parameters);
    assert(ContactReseal(.pending).Parameters == Reseal.Parameters);
}

/// A row's `stored_at` in whole microseconds, as `int8`: what a login or a refresh last set
/// it to. The re-encrypt sweep leaves it, so it names the token a row holds, not its
/// sealing. Postgres keeps microseconds, and `extract` answers in exact numeric.
const stored_at_us = "(extract(epoch FROM stored_at) * 1000000)::int8";

/// A character's sealed token, and its `stored_at` in microseconds: the five columns in
/// `decodeSealed`'s order, then the int8. No row when none is stored.
pub const Read = query.Statement(
    "SELECT version, key_id, nonce, tag, ciphertext, " ++ stored_at_us ++
        " FROM esi_tokens WHERE character_id = $1",
    &.{.int8},
    &.{ .int2, .int2, .bytea, .bytea, .bytea, .int8 },
);

/// A refreshed token, sealed, written only while the row still holds the token it was read
/// with (`stored_at` $7, as `Read` returned it), so a login's token stored since is never
/// overwritten. Returns the character's ID when the row was written.
pub const Refreshed = query.Statement(
    "UPDATE esi_tokens SET version = $2, key_id = $3, nonce = $4, tag = $5, ciphertext = $6, " ++
        "stored_at = now() WHERE character_id = $1 AND " ++ stored_at_us ++ " = $7 RETURNING character_id",
    &.{ .int8, .int2, .int2, .bytea, .bytea, .bytea, .int8 },
    &.{.int8},
);

/// A refused token's row, deleted only while it still holds the token it was read with
/// (`stored_at` $2), so a login's token stored since is never deleted with it. Returns the
/// character's ID when the row went.
pub const Forget = query.Statement(
    "DELETE FROM esi_tokens WHERE character_id = $1 AND " ++ stored_at_us ++ " = $2 RETURNING character_id",
    &.{ .int8, .int8 },
    &.{.int8},
);

pub const RowError = error{
    /// A field read back that is null or not a value of its column's type.
    RowInvalid,
    /// A key ID read back outside 0 to 255.
    KeyIdInvalid,
    /// A character ID read back that is not above zero.
    CharacterIdInvalid,
};

/// A key ID column: an int2 from 0 to 255.
pub fn decodeKeyId(field: ?[]const u8) RowError!u8 {
    const bytes = field orelse return error.RowInvalid;
    const value = query.decodeInt(i16, bytes) catch return error.RowInvalid;
    if (value < 0 or value > std.math.maxInt(u8)) return error.KeyIdInvalid;
    const id: u8 = @intCast(value);
    return id;
}

/// A character ID column: an int8 above zero.
pub fn decodeCharacterId(field: ?[]const u8) RowError!u64 {
    const bytes = field orelse return error.RowInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.RowInvalid;
    if (value <= 0) return error.CharacterIdInvalid;
    const id: u64 = @intCast(value);
    return id;
}

/// The sealed part of a row: version, key ID, nonce, tag and ciphertext, in that column
/// order. Lengths are left to `seal.open`, which names each wrong one, and so is a version
/// outside u8, read as 0, which no row is sealed with.
pub fn decodeSealed(fields: [5]?[]const u8) RowError!seal.Stored {
    const version_bytes = fields[0] orelse return error.RowInvalid;
    const version = query.decodeInt(i16, version_bytes) catch return error.RowInvalid;
    const key_id = try decodeKeyId(fields[1]);
    const stored: seal.Stored = .{
        // A version seal.zig can't know still opens as `error.VersionUnknown`.
        .version = if (version >= 0 and version <= std.math.maxInt(u8)) @intCast(version) else 0,
        .key_id = key_id,
        .nonce = fields[2] orelse return error.RowInvalid,
        .tag = fields[3] orelse return error.RowInvalid,
        .ciphertext = fields[4] orelse return error.RowInvalid,
    };
    return stored;
}

/// The parameters that write `sealed` as a key's check value.
pub fn insertCheckParameters(sealed: *const seal.Sealed) InsertCheck.Parameters {
    assert(sealed.version == seal.version);
    assert(sealed.len > 0 and sealed.len <= seal.token_size_max);
    return .{
        .{ .int2 = sealed.key_id },
        .{ .int2 = sealed.version },
        .{ .bytea = &sealed.nonce },
        .{ .bytea = &sealed.tag },
        .{ .bytea = sealed.ciphertextSlice() },
    };
}

/// The parameters that store `sealed` as `character_id`'s refresh token, holding
/// `scopes`, for `user`, logged with `detail`.
pub fn storeParameters(
    character_id: u64,
    sealed: *const seal.Sealed,
    scopes: u64,
    user: u64,
    detail: []const u8,
) error{ CharacterIdInvalid, ScopesInvalid, UserIdInvalid }!Store.Parameters {
    assert(sealed.version == seal.version);
    assert(sealed.len > 0 and sealed.len <= seal.token_size_max);
    if (character_id == 0 or character_id > std.math.maxInt(i64)) return error.CharacterIdInvalid;
    // A token is stored only when it holds some scope, as the column's check repeats.
    if (scopes == 0 or scopes > std.math.maxInt(i64)) return error.ScopesInvalid;
    if (user == 0 or user > std.math.maxInt(i64)) return error.UserIdInvalid;
    return .{
        .{ .int8 = @intCast(character_id) },
        .{ .int2 = sealed.version },
        .{ .int2 = sealed.key_id },
        .{ .bytea = &sealed.nonce },
        .{ .bytea = &sealed.tag },
        .{ .bytea = sealed.ciphertextSlice() },
        .{ .int8 = @intCast(scopes) },
        .{ .int8 = @intCast(user) },
        .{ .text = detail },
    };
}

/// The parameters that remove `character_id`'s token at `user`'s asking, logged with
/// `detail`.
pub fn removeParameters(character_id: u64, user: u64, detail: []const u8) error{ CharacterIdInvalid, UserIdInvalid }!Remove.Parameters {
    assert(detail.len > 0);
    if (character_id == 0 or character_id > std.math.maxInt(i64)) return error.CharacterIdInvalid;
    if (user == 0 or user > std.math.maxInt(i64)) return error.UserIdInvalid;
    const parameters: Remove.Parameters = .{ .{ .int8 = @intCast(character_id) }, .{ .int8 = @intCast(user) }, .{ .text = detail } };
    assert(parameters[0].?.int8 > 0);
    return parameters;
}

/// The parameters that move `character_id`'s row, read with `old_nonce`, to `sealed`.
/// The character ID came from a row `decodeCharacterId` checked.
pub fn resealParameters(character_id: u64, sealed: *const seal.Sealed, old_nonce: *const [seal.nonce_length]u8) Reseal.Parameters {
    assert(character_id > 0 and character_id <= std.math.maxInt(i64));
    assert(!std.mem.eql(u8, &sealed.nonce, old_nonce));
    return .{
        .{ .int8 = @intCast(character_id) },
        .{ .int2 = sealed.version },
        .{ .int2 = sealed.key_id },
        .{ .bytea = &sealed.nonce },
        .{ .bytea = &sealed.tag },
        .{ .bytea = sealed.ciphertextSlice() },
        .{ .bytea = old_nonce },
    };
}

/// The values for `Refreshed`: the character, its new sealed token, and the row's
/// `stored_at` as read.
pub fn refreshedParameters(character_id: u64, sealed: *const seal.Sealed, stored_at: i64) Refreshed.Parameters {
    assert(character_id > 0 and character_id <= std.math.maxInt(i64));
    assert(sealed.len > 0 and sealed.len <= seal.token_size_max);
    return .{
        .{ .int8 = @intCast(character_id) },
        .{ .int2 = sealed.version },
        .{ .int2 = sealed.key_id },
        .{ .bytea = &sealed.nonce },
        .{ .bytea = &sealed.tag },
        .{ .bytea = sealed.ciphertextSlice() },
        .{ .int8 = stored_at },
    };
}

/// The values for `Forget`: the character, and the row's `stored_at` as read.
pub fn forgetParameters(character_id: u64, stored_at: i64) Forget.Parameters {
    assert(character_id > 0 and character_id <= std.math.maxInt(i64));
    const parameters: Forget.Parameters = .{ .{ .int8 = @intCast(character_id) }, .{ .int8 = stored_at } };
    assert(parameters[0].?.int8 > 0);
    return parameters;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const wire = @import("../pg/wire.zig");

fn int2Field(value: i16) [2]u8 {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &bytes, value, .big);
    return bytes;
}

test "decodeKeyId: 0 to 255, and nothing else" {
    try testing.expectEqual(@as(u8, 0), try decodeKeyId(&int2Field(0)));
    try testing.expectEqual(@as(u8, 255), try decodeKeyId(&int2Field(255)));
    try testing.expectError(error.KeyIdInvalid, decodeKeyId(&int2Field(256)));
    try testing.expectError(error.KeyIdInvalid, decodeKeyId(&int2Field(-1)));
    try testing.expectError(error.RowInvalid, decodeKeyId(null));
    try testing.expectError(error.RowInvalid, decodeKeyId("\x00\x01\x02"));
}

test "decodeCharacterId: above zero, as int8" {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, 2112345678, .big);
    try testing.expectEqual(@as(u64, 2112345678), try decodeCharacterId(&bytes));
    std.mem.writeInt(i64, &bytes, 0, .big);
    try testing.expectError(error.CharacterIdInvalid, decodeCharacterId(&bytes));
    std.mem.writeInt(i64, &bytes, -5, .big);
    try testing.expectError(error.CharacterIdInvalid, decodeCharacterId(&bytes));
    try testing.expectError(error.RowInvalid, decodeCharacterId(null));
    try testing.expectError(error.RowInvalid, decodeCharacterId(bytes[0..4]));
}

test "decodeSealed: each field is checked; lengths are left to opening" {
    const version = int2Field(1);
    const key = int2Field(7);
    const row = try decodeSealed(.{ &version, &key, "n", "t", "c" });
    try testing.expectEqual(@as(u8, 1), row.version);
    try testing.expectEqual(@as(u8, 7), row.key_id);
    try testing.expectEqualStrings("n", row.nonce);
    try testing.expectEqualStrings("c", row.ciphertext);
    // A version outside u8 becomes 0, which no row seals with, so opening names it.
    const far = int2Field(300);
    try testing.expectEqual(@as(u8, 0), (try decodeSealed(.{ &far, &key, "n", "t", "c" })).version);
    try testing.expectError(error.RowInvalid, decodeSealed(.{ null, &key, "n", "t", "c" }));
    try testing.expectError(error.RowInvalid, decodeSealed(.{ &version, &key, null, "t", "c" }));
    try testing.expectError(error.RowInvalid, decodeSealed(.{ &version, &key, "n", null, "c" }));
    try testing.expectError(error.RowInvalid, decodeSealed(.{ &version, &key, "n", "t", null }));
    try testing.expectError(error.KeyIdInvalid, decodeSealed(.{ &version, &int2Field(-2), "n", "t", "c" }));
}

test "parameters: each statement's values, written as an extended query" {
    var sealed: seal.Sealed = .{
        .version = seal.version,
        .key_id = 3,
        .nonce = @splat(0xaa),
        .tag = @splat(0xbb),
        .ciphertext = @splat(0xcc),
        .len = 5,
    };
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    const check = insertCheckParameters(&sealed);
    try testing.expectEqual(@as(i16, 3), check[0].?.int2);
    try testing.expectEqual(@as(usize, 5), check[4].?.bytea.len);
    _ = try query.startExtended(&writer, InsertCheck, &check);
    const store = try storeParameters(2112345678, &sealed, 0b11, 4, "character 2112345678: My characters");
    try testing.expectEqual(@as(i64, 2112345678), store[0].?.int8);
    try testing.expectEqual(@as(i16, 3), store[2].?.int2);
    try testing.expectEqual(@as(i64, 0b11), store[6].?.int8);
    try testing.expectEqual(@as(i64, 4), store[7].?.int8);
    _ = try query.startExtended(&writer, Store, &store);
    const too_big = @as(u64, std.math.maxInt(i64)) + 1;
    try testing.expectError(error.CharacterIdInvalid, storeParameters(0, &sealed, 1, 4, "d"));
    try testing.expectError(error.CharacterIdInvalid, storeParameters(too_big, &sealed, 1, 4, "d"));
    // No scope, or one past an int8, is never stored; nor is a token for no user.
    try testing.expectError(error.ScopesInvalid, storeParameters(9, &sealed, 0, 4, "d"));
    try testing.expectError(error.ScopesInvalid, storeParameters(9, &sealed, too_big, 4, "d"));
    try testing.expectError(error.UserIdInvalid, storeParameters(9, &sealed, 1, 0, "d"));
    const removal = try removeParameters(9, 4, "character 9");
    try testing.expectEqual(@as(i64, 4), removal[1].?.int8);
    _ = try query.startExtended(&writer, Remove, &removal);
    try testing.expectError(error.CharacterIdInvalid, removeParameters(0, 4, "d"));
    try testing.expectError(error.UserIdInvalid, removeParameters(9, too_big, "d"));
    const old: [seal.nonce_length]u8 = @splat(0x11);
    const moved = resealParameters(9, &sealed, &old);
    try testing.expectEqual(@as(i64, 9), moved[0].?.int8);
    try testing.expectEqualSlices(u8, &old, moved[6].?.bytea);
    _ = try query.startExtended(&writer, Reseal, &moved);
    const refreshed = refreshedParameters(9, &sealed, 1_765_000_000_123_456);
    try testing.expectEqual(@as(i64, 9), refreshed[0].?.int8);
    try testing.expectEqual(@as(usize, 5), refreshed[5].?.bytea.len);
    try testing.expectEqual(@as(i64, 1_765_000_000_123_456), refreshed[6].?.int8);
    _ = try query.startExtended(&writer, Refreshed, &refreshed);
    const forget = forgetParameters(9, -1);
    try testing.expectEqual(@as(i64, 9), forget[0].?.int8);
    try testing.expectEqual(@as(i64, -1), forget[1].?.int8);
    _ = try query.startExtended(&writer, Forget, &forget);
    const read: Read.Parameters = .{.{ .int8 = 9 }};
    _ = try query.startExtended(&writer, Read, &read);
    const batch: SweepBatch.Parameters = .{ .{ .int2 = 3 }, .{ .int8 = 0 } };
    _ = try query.startExtended(&writer, SweepBatch, &batch);
}

test "schema: the table checks match the sealed row's sizes" {
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(nonce) = 24") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(tag) = 16") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "BETWEEN 1 AND 512") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "ON DELETE CASCADE") != null);
    try testing.expect(std.mem.find(u8, SweepBatch.text, "LIMIT 32") != null);
    try testing.expect(std.mem.find(u8, SweepBatch.text, "WHERE key_id = $1 AND character_id > $2 ") != null);
    // A refresh writes or deletes only the token it read, never one a login stored since,
    // and its own write sets the time the next refresh reads.
    const condition = "WHERE character_id = $1 AND (extract(epoch FROM stored_at) * 1000000)::int8 = ";
    try testing.expect(std.mem.find(u8, Forget.text, condition ++ "$2 RETURNING") != null);
    try testing.expect(std.mem.find(u8, Refreshed.text, condition ++ "$7 RETURNING") != null);
    try testing.expect(std.mem.find(u8, Refreshed.text, "stored_at = now()") != null);
    try testing.expect(std.mem.find(u8, Store.text, "stored_at = now()") != null);
    // The sweep moves a row without touching the time, so a refresh in flight still lands.
    try testing.expect(std.mem.find(u8, Reseal.text, "stored_at") == null);
    try testing.expect(std.mem.startsWith(u8, Read.text, "SELECT version, key_id, nonce, tag, ciphertext, (extract"));
    // Both reads return the sealed columns in `decodeSealed`'s order.
    try testing.expect(std.mem.startsWith(u8, Checks.text, "SELECT version, key_id, nonce, tag, ciphertext "));
    try testing.expect(std.mem.startsWith(u8, SweepBatch.text, "SELECT character_id, version, key_id, nonce, tag, ciphertext "));
}
