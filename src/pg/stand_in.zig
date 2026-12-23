//! A stand-in Postgres: the few backend answers the app's login and migrations need, for
//! tests, the simulator and tools/serve_check.zig.
//!
//! Job:
//!   Take a connection's frontend bytes and write what Postgres would answer: the SASL
//!   offer for the startup message, then SCRAM-SHA-256 with the given password (the
//!   client's proof checked, the server's signature sent), then queries. The answers are
//!   the ones the migrator (migrate.zig) and a plain `SELECT 1` get from a real server:
//!   the migrations table's creation, the read of its versions as one row, each step as
//!   one INSERT, which raises the schema's version; any other simple query is a syntax
//!   error. An extended query is told apart by its Parse's text: the migrator's read; the
//!   token check's reads (tokens/check.zig) and the token sweep's (tokens/sweep.zig), which
//!   find no rows, as on a database with no tokens and no check values yet; and the token
//!   check's insert, which returns the key ID its Bind named and is then forgotten, so
//!   every start finds a fresh install. With a `Users` store, it also answers the login's
//!   statements (src/users/root.zig) against that store, as Postgres would against the
//!   users and characters tables, unique key and foreign keys included, and the login's
//!   store of a sealed refresh token (src/tokens/store.zig's `Store`) into a token table
//!   that goes with its character, as `esi_tokens` does, and the admin pages' audit log
//!   entries and reads (src/admin/). With a `Groups` store too, it answers the group
//!   statements (src/storage/groups.zig) against it, as Postgres would against migration
//!   8's tables, checks, triggers and foreign keys. Any other extended query is a syntax
//!   error.
//!
//!   It does no I/O and imports nothing but std, so a build tool can take this file alone.
//!   The schema's version is the caller's, so every connection to one stand-in database
//!   shares it.
//!
//! Inputs:
//!   The options (the user, database and password it takes, the salt, the iteration count
//!   and the server's nonce); then the bytes the client sent, any number of whole messages
//!   followed by part of one.
//!
//! Outputs:
//!   The backend messages, appended to the caller's buffer; `feed` returns how many input
//!   bytes it took, always whole messages. A wrong password, user or database is answered
//!   with Postgres's FATAL error, after which the connection takes nothing more
//!   (`closed`).
//!
//! `Process` runs it as a child process listening on a free port of 127.0.0.1, for tests
//! and tools that start the real server and need a Postgres for it to migrate: the child
//! answers every connection until the parent tells it to stop, then exits with the
//! schema's version as its status.
//!
//! Limits: `message_size_max` per frontend message, the SCRAM messages' own sizes;
//! `process_connections_max` connections to the child at once.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.standard;

/// The largest frontend message taken. Reason: a migration step with its INSERT, the
/// largest the app sends, fits well inside.
pub const message_size_max: u32 = 256 * 1024;
/// The largest SCRAM message either side writes here.
const scram_size_max: u32 = 512;
const key_size: u32 = Sha256.digest_length;
const protocol_version: i32 = 3 << 16;

pub const Options = struct {
    user: []const u8,
    database: []const u8,
    password: []const u8,
    salt: [16]u8 = "stand-in-salt-16".*,
    iterations: u32 = 4096,
    /// Appended to the client's nonce: printable, with no comma.
    server_nonce: []const u8 = "standInServerNonce",
    /// The applied version the migrator's read reports as changed since it ran, if any.
    changed: ?u32 = null,
    /// The password salted with `salt` over `iterations` (PBKDF2), when the caller worked
    /// it out once for every connection; otherwise each login works it out again.
    salted: ?*const [key_size]u8 = null,
};

/// The password salted as SCRAM-SHA-256 stores it: PBKDF2-HMAC-SHA-256 over `salt`.
pub fn saltedPassword(options: *const Options, out: *[key_size]u8) void {
    assert(options.password.len > 0);
    assert(options.iterations >= 4096);
    std.crypto.pwhash.pbkdf2(out, options.password, &options.salt, options.iterations, HmacSha256) catch unreachable;
}

pub const Error = error{
    /// The client sent something Postgres would refuse outright.
    Malformed,
    /// The caller's output buffer has no room for the answer.
    OutputFull,
};

pub const State = enum { startup, sasl_initial, sasl_response, ready, closed };

/// The output buffer the answers go into.
pub const Output = struct {
    buffer: []u8,
    length: u32 = 0,
    /// Where the open message's length word goes.
    open_at: ?u32 = null,

    fn begin(self: *Output, kind: u8) Error!void {
        assert(self.open_at == null);
        assert(self.length <= self.buffer.len);
        try self.bytes(&.{ kind, 0, 0, 0, 0 });
        self.open_at = self.length - 4;
    }

    fn bytes(self: *Output, value: []const u8) Error!void {
        assert(self.length <= self.buffer.len);
        if (self.buffer.len - self.length < value.len) return error.OutputFull;
        @memcpy(self.buffer[self.length..][0..value.len], value);
        self.length += @intCast(value.len);
    }

    fn int(self: *Output, comptime T: type, value: T) Error!void {
        var word: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &word, value, .big);
        try self.bytes(&word);
        assert(self.length >= @sizeOf(T));
    }

    fn string(self: *Output, value: []const u8) Error!void {
        assert(std.mem.findScalar(u8, value, 0) == null);
        try self.bytes(value);
        try self.bytes(&.{0});
        assert(self.length > value.len);
    }

    fn finish(self: *Output) void {
        const at = self.open_at.?;
        assert(self.length >= at + 4);
        std.mem.writeInt(i32, self.buffer[at..][0..4], @intCast(self.length - at), .big);
        self.open_at = null;
    }

    /// One message whose body is `body`.
    fn message(self: *Output, kind: u8, body: []const u8) Error!void {
        assert(self.open_at == null);
        try self.begin(kind);
        try self.bytes(body);
        self.finish();
        assert(self.open_at == null);
    }

    fn ready(self: *Output) Error!void {
        assert(self.open_at == null);
        try self.message('Z', "I");
    }
};

/// The extended queries the stand-in tells apart, by their Parse's text.
const Extended = enum(u8) {
    migration_read,
    keys_in_use,
    checks,
    insert_check,
    sweep_batch,
    find_character,
    create_user,
    link_alt,
    unlink,
    name_main,
    store_token,
    list_characters,
    choose_main,
    remove_character,
    set_label,
    read_account,
    save_account,
    read_leave,
    save_leave,
    append_audit,
    list_leaves,
    list_availability,
    /// A group statement (src/storage/groups.zig); `group_action` says which.
    group_change,
    /// A groups admin read (src/admin/group_reads.zig); `group_read` says which.
    group_read,
    /// The contact email's statements (src/users/contact.zig).
    read_contact,
    set_contact,
    read_pending,
    confirm_contact,
    remove_contact,
    unknown,
};

/// What the Parse with SQL `text` asks, by the statement's opening words.
fn extendedOf(text: []const u8) Extended {
    const known = [_]struct { start: []const u8, kind: Extended }{
        .{ .start = "SELECT coalesce(max(version), 0)::int4, count(*)::int8, (SELECT min(m.version) FROM schema_migrations", .kind = .migration_read },
        .{ .start = "SELECT DISTINCT key_id FROM esi_tokens", .kind = .keys_in_use },
        .{ .start = "SELECT version, key_id, nonce, tag, ciphertext FROM token_key_checks", .kind = .checks },
        .{ .start = "INSERT INTO token_key_checks", .kind = .insert_check },
        .{ .start = "SELECT character_id, version, key_id, nonce, tag, ciphertext FROM esi_tokens", .kind = .sweep_batch },
        .{ .start = "SELECT user_id, owner_hash FROM characters WHERE character_id = $1", .kind = .find_character },
        .{ .start = "WITH created AS (INSERT INTO users", .kind = .create_user },
        .{ .start = "WITH linked AS (INSERT INTO characters", .kind = .link_alt },
        .{ .start = "WITH gone AS (DELETE FROM characters WHERE character_id = $1 AND owner_hash = $2 AND user_id = $3", .kind = .unlink },
        .{ .start = "WITH named AS (UPDATE users SET main_character_id = $2", .kind = .name_main },
        .{ .start = "INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext)", .kind = .store_token },
        .{ .start = "SELECT c.character_id, c.name, coalesce(c.character_id = u.main_character_id, false), c.label", .kind = .list_characters },
        .{ .start = "UPDATE characters SET label = $3 WHERE user_id = $1 AND character_id = $2", .kind = .set_label },
        .{ .start = "UPDATE users u SET main_character_id = c.character_id FROM characters c", .kind = .choose_main },
        .{ .start = "WITH owner AS (SELECT main_character_id FROM users WHERE id = $1 FOR NO KEY UPDATE) DELETE", .kind = .remove_character },
        .{ .start = "SELECT timezone, availability FROM users WHERE id = $1", .kind = .read_account },
        .{ .start = "UPDATE users SET timezone = $2, availability = $3 WHERE id = $1 RETURNING id", .kind = .save_account },
        .{ .start = "SELECT extract(epoch FROM leave_start)::int8 AS leave_start, extract(epoch FROM leave_end)::int8 AS leave_end, leave_note FROM users WHERE id = $1", .kind = .read_leave },
        .{ .start = "UPDATE users SET leave_start = to_timestamp($2), leave_end = to_timestamp($3), leave_note = $4 WHERE id = $1 RETURNING id", .kind = .save_leave },
        .{ .start = "INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) VALUES ($1, $2, $3, $4) RETURNING id", .kind = .append_audit },
        .{ .start = "SELECT c.name, (SELECT count(*) FROM characters a WHERE a.user_id = u.id), extract(epoch FROM u.leave_start)::int8", .kind = .list_leaves },
        .{ .start = "SELECT u.timezone, u.availability, c.name FROM users u JOIN characters c ON c.user_id = u.id AND c.character_id = u.main_character_id ORDER BY u.timezone NULLS LAST, u.id", .kind = .list_availability },
        .{ .start = "SELECT confirmed_version, confirmed_key_id, confirmed_nonce, confirmed_tag, confirmed_ciphertext, pending_version", .kind = .read_contact },
        .{ .start = "WITH contact_admitted AS (SELECT contact_admit($1) AS who), mail_queued AS (INSERT INTO mail_queue", .kind = .set_contact },
        .{ .start = "SELECT pending_token_hash, pending_nonce, pending_ends_at > now() FROM contact_addresses", .kind = .read_pending },
        .{ .start = "WITH before AS (SELECT user_id, confirmed_version IS NOT NULL AS had FROM contact_addresses", .kind = .confirm_contact },
        .{ .start = "WITH contact_removed AS (UPDATE contact_addresses SET confirmed_version = NULL", .kind = .remove_contact },
    };
    for (known) |each| {
        if (std.mem.startsWith(u8, text, each.start)) return each.kind;
    }
    return .unknown;
}

/// The first parameter of a Bind, as a binary int2: the key ID of the token check's insert.
fn bindFirstInt2(body: []const u8) Error!i16 {
    var reader: Reader = .{ .body = body };
    _ = try reader.string(); // The portal.
    _ = try reader.string(); // The statement.
    const formats = std.mem.readInt(i16, (try reader.take(2))[0..2], .big);
    if (formats < 0 or formats > 64) return error.Malformed;
    _ = try reader.take(@as(u32, @intCast(formats)) * 2);
    const count = std.mem.readInt(i16, (try reader.take(2))[0..2], .big);
    if (count < 1) return error.Malformed;
    if (try reader.int32() != 2) return error.Malformed;
    const value = std.mem.readInt(i16, (try reader.take(2))[0..2], .big);
    assert(reader.position <= body.len);
    return value;
}

/// A Bind's parameter values, each its bytes or null for NULL, up to `values.len`; returns
/// how many it holds. The values point into `body`.
fn bindValues(body: []const u8, values: []?[]const u8) Error!u32 {
    assert(values.len > 0);
    var reader: Reader = .{ .body = body };
    _ = try reader.string(); // The portal.
    _ = try reader.string(); // The statement.
    const formats = std.mem.readInt(i16, (try reader.take(2))[0..2], .big);
    if (formats < 0 or formats > 64) return error.Malformed;
    _ = try reader.take(@as(u32, @intCast(formats)) * 2);
    const count = std.mem.readInt(i16, (try reader.take(2))[0..2], .big);
    if (count < 0 or count > values.len) return error.Malformed;
    for (values[0..@intCast(count)]) |*value| {
        const length = std.mem.readInt(i32, (try reader.take(4))[0..4], .big);
        value.* = if (length < 0) null else try reader.take(@intCast(length));
    }
    assert(reader.position <= body.len);
    assert(count <= values.len);
    return @intCast(count);
}

/// Parameters a statement binds at most (a group edit's six, src/storage/groups.zig), and
/// the bytes each may hold: 240, a leave's note or a group's description at its longest,
/// the longest text a statement binds, and a few past it, so the checks below are what
/// refuse one too long.
const bound_max: u32 = 6;
const bound_size_max: u32 = 248;
/// Migration 7's limits (users/leave.zig): a leave's longest run in seconds and its note's
/// longest in bytes. Copies, since the stand-in builds as a module of its own; the leave
/// tests check they agree.
pub const leave_seconds_max: i64 = 365 * 24 * 60 * 60;
pub const leave_note_size_max: u32 = 240;
pub const leave_time_max: i64 = 253_402_300_799;
/// The do-not-kick list's window and its rows (src/admin/leave_list.zig), repeated for the
/// same reason.
pub const leave_list_days_ahead: i64 = 14;
pub const leave_list_rows_max: u32 = 128;
/// The token store's parameters, and the longest ciphertext it keeps: the token module's
/// `token_size_max`, which this file can't import (a test in src/users/link.zig checks they match).
const store_parameters: u32 = 6;
pub const token_bytes_max: u32 = 512;
/// Characters one user may have, as constants.zig sets it. A copy, since the stand-in builds
/// as a module of its own; the users tests check the two agree.
pub const characters_per_user_max: u32 = 256;
/// The SQLSTATE migration 3's trigger raises for a user at the cap (users/root.zig).
pub const characters_full_sqlstate = "UC001";
/// Migration 10's limits and refusal (src/users/contact.zig): copies, since the stand-in
/// builds as a module of its own; the contact tests check they agree.
pub const contact_address_size_max: u32 = 254;
pub const contact_confirmations_max: u8 = 3;
pub const contact_confirmations_sqlstate = "UE001";
/// The emails one person is queued a day (src/constants.zig), a copy for the same reason.
pub const mail_per_user_daily_max: u8 = 10;
/// The mail queue's longest sealed message (src/mail/message.zig), a copy for the same reason.
pub const mail_message_size_max: u32 = 1 + contact_address_size_max + 1 + 120 + 2 + 8 * 1024;

/// A contact statement's Bind, kept for its Sync.
const ContactBound = struct {
    user: i64 = 0,
    sealed: ?Users.SealedAddress = null,
    hash: [32]u8 = @splat(0),
    nonce: [24]u8 = @splat(0),
    mail: Users.SealedMail = .{},
    /// The install's daily cap a set binds for `mail_admit`.
    day_cap: i32 = 0,
};

fn writeSealed(out: *Output, sealed: ?Users.SealedAddress) Error!void {
    const held = sealed orelse {
        for (0..5) |_| try out.int(i32, -1);
        return;
    };
    try out.int(i32, 2);
    try out.int(i16, held.version);
    try out.int(i32, 2);
    try out.int(i16, held.key_id);
    try out.int(i32, 24);
    try out.bytes(&held.nonce);
    try out.int(i32, 16);
    try out.bytes(&held.tag);
    try out.int(i32, held.len);
    try out.bytes(held.ciphertext[0..held.len]);
}

/// `ReadContact`: both addresses, a pending one with its end and whether its link works;
/// no row for a user who never asked.
fn readContact(store: *Users, user: i64, out: *Output) Error!?*const [5]u8 {
    const row = store.contactRow(user) orelse return null;
    try out.begin('D');
    try out.int(i16, 12);
    try writeSealed(out, row.confirmed);
    try writeSealed(out, row.pending);
    if (row.pending != null) {
        try out.int(i32, 8);
        try out.int(i64, 1_800_000_000);
        try out.int(i32, 1);
        try out.bytes(if (row.live) "\x01" else "\x00");
    } else {
        try out.int(i32, -1);
        try out.int(i32, -1);
    }
    out.finish();
    return null;
}

/// `SetPending`: `contact_admit`'s daily confirmations, then the pending address, its
/// hash and a working link, and one queued email; the user's ID back. A user the store
/// doesn't hold breaks the foreign key.
fn setContact(store: *Users, bound: *const ContactBound, out: *Output) Error!?*const [5]u8 {
    if (store.userRow(bound.user) == null) return "23503";
    const row = store.contactRow(bound.user) orelse for (&store.contacts) |*free| {
        if (free.user == 0) break free;
    } else return "53100";
    if (row.user == bound.user and row.confirmations >= contact_confirmations_max) return contact_confirmations_sqlstate;
    // `mail_admit`: the install's cap over every email queued, then the person's day.
    if (store.contact_mails >= bound.day_cap) return "UM003";
    if (row.user == bound.user and row.mails >= mail_per_user_daily_max) return "UM002";
    row.user = bound.user;
    row.pending = bound.sealed.?;
    row.hash = bound.hash;
    row.live = true;
    row.confirmations += 1;
    row.mails += 1;
    store.contact_mails += 1;
    store.last_mail = bound.mail;
    try idRow(out, bound.user);
    return null;
}

/// `ReadPending`: the hash, the nonce and whether the link works; no row when nothing waits.
fn readPending(store: *Users, user: i64, out: *Output) Error!?*const [5]u8 {
    const row = store.contactRow(user) orelse return null;
    const pending = row.pending orelse return null;
    try out.begin('D');
    try out.int(i16, 3);
    try out.int(i32, 32);
    try out.bytes(&row.hash);
    try out.int(i32, 24);
    try out.bytes(&pending.nonce);
    try out.int(i32, 1);
    try out.bytes(if (row.live) "\x01" else "\x00");
    out.finish();
    return null;
}

/// `Confirm`: the pending address becomes the confirmed one when its nonce is the bound
/// one and its link works, with its audit entry; the user's ID back, or no row.
fn confirmContact(store: *Users, bound: *const ContactBound, out: *Output) Error!?*const [5]u8 {
    const row = store.contactRow(bound.user) orelse return null;
    const pending = row.pending orelse return null;
    if (!row.live or !std.mem.eql(u8, &pending.nonce, &bound.nonce)) return null;
    const action: []const u8 = if (row.confirmed == null) "contact.confirmed" else "contact.changed";
    row.confirmed = pending;
    row.pending = null;
    row.live = false;
    row.hash = @splat(0);
    contactAudit(store, bound.user, action);
    try idRow(out, bound.user);
    return null;
}

/// `Remove`: both addresses cleared, with its audit entry when there was one; the count.
fn removeContact(store: *Users, user: i64, out: *Output) Error!?*const [5]u8 {
    var count: i64 = 0;
    if (store.contactRow(user)) |row| {
        if (row.confirmed != null or row.pending != null) {
            row.confirmed = null;
            row.pending = null;
            row.live = false;
            row.hash = @splat(0);
            contactAudit(store, user, "contact.removed");
            count = 1;
        }
    }
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, 8);
    try out.int(i64, count);
    out.finish();
    return null;
}

fn contactAudit(store: *Users, user: i64, action: []const u8) void {
    assert(action.len <= bound_size_max);
    store.audits += 1;
    store.audit_actor = user;
    store.audit_subject = user;
    @memcpy(store.audit_action[0..action.len], action);
    store.audit_action_len = @intCast(action.len);
}

/// The users and characters the login's statements read and write, shared by every
/// connection to one stand-in database. A user's main of 0 is NULL; an ID of 0 is a free
/// row.
pub const Users = struct {
    pub const users_max: u32 = 16;
    pub const characters_max: u32 = 32;

    /// A contact address, sealed as the app bound it.
    pub const SealedAddress = struct {
        version: i16 = 0,
        key_id: i16 = 0,
        nonce: [24]u8 = @splat(0),
        tag: [16]u8 = @splat(0),
        ciphertext: [contact_address_size_max]u8 = @splat(0),
        len: u16 = 0,
    };

    /// A queued email as a set binds it.
    pub const SealedMail = struct {
        kind: i16 = 0,
        key_id: i16 = 0,
        nonce: [24]u8 = @splat(0),
        tag: [16]u8 = @splat(0),
        ciphertext: [mail_message_size_max]u8 = @splat(0),
        len: u16 = 0,
    };

    /// A person's contact email row: each address as bound, the pending token's hash,
    /// whether its link still works (a test ends it by hand), and the day's confirmations.
    pub const Contact = struct {
        user: i64 = 0,
        confirmed: ?SealedAddress = null,
        pending: ?SealedAddress = null,
        hash: [32]u8 = @splat(0),
        live: bool = false,
        confirmations: u8 = 0,
        /// Emails queued for this person today, as `mail_days` counts them.
        mails: u8 = 0,
    };

    pub fn contactRow(store: *Users, user: i64) ?*Contact {
        assert(user > 0);
        for (&store.contacts) |*row| {
            if (row.user == user) return row;
        }
        return null;
    }

    pub const User = struct {
        id: i64 = 0,
        main: i64 = 0,
        /// The timezone and availability as stored (migration 6); null is NULL.
        timezone: [bound_size_max]u8 = undefined,
        timezone_len: ?u8 = null,
        availability: [bound_size_max]u8 = undefined,
        availability_len: ?u8 = null,
        /// The leave as stored (migration 7), in UTC seconds; null is NULL.
        leave_start: ?i64 = null,
        leave_end: ?i64 = null,
        leave_note: [bound_size_max]u8 = undefined,
        leave_note_len: ?u8 = null,

        /// The stored timezone, or null for NULL.
        pub fn timezoneSlice(user: *const User) ?[]const u8 {
            assert(user.id > 0);
            const len = user.timezone_len orelse return null;
            assert(len <= bound_size_max);
            return user.timezone[0..len];
        }

        /// The stored leave note, or null for NULL.
        pub fn leaveNoteSlice(user: *const User) ?[]const u8 {
            assert(user.id > 0);
            const len = user.leave_note_len orelse return null;
            assert(len <= bound_size_max);
            return user.leave_note[0..len];
        }

        /// The stored availability, or null for NULL.
        pub fn availabilitySlice(user: *const User) ?[]const u8 {
            assert(user.id > 0);
            const len = user.availability_len orelse return null;
            assert(len <= bound_size_max);
            return user.availability[0..len];
        }
    };
    pub const Character = struct {
        id: i64 = 0,
        user: i64 = 0,
        owner: [bound_size_max]u8 = undefined,
        owner_len: u8 = 0,
        name: [bound_size_max]u8 = undefined,
        name_len: u8 = 0,
        label: [bound_size_max]u8 = undefined,
        /// Null when the character has no label (migration 5's NULL).
        label_len: ?u8 = null,

        /// The label, or null when it has none.
        pub fn labelSlice(character: *const Character) ?[]const u8 {
            assert(character.id > 0);
            const len = character.label_len orelse return null;
            assert(len > 0 and len <= bound_size_max);
            return character.label[0..len];
        }

        pub fn ownerSlice(character: *const Character) []const u8 {
            assert(character.id > 0);
            return character.owner[0..character.owner_len];
        }

        pub fn nameSlice(character: *const Character) []const u8 {
            assert(character.id > 0);
            return character.name[0..character.name_len];
        }
    };

    /// A character's sealed refresh token: one per character, as `esi_tokens`'s key keeps.
    pub const Token = struct {
        character: i64 = 0,
        version: i16 = 0,
        key_id: i16 = 0,
        nonce: [24]u8 = undefined,
        tag: [16]u8 = undefined,
        ciphertext: [token_bytes_max]u8 = undefined,
        len: u16 = 0,
        /// Stores into this row so far, replacements included.
        stores: u32 = 0,

        pub fn ciphertextSlice(token: *const Token) []const u8 {
            assert(token.character > 0);
            assert(token.len > 0 and token.len <= token_bytes_max);
            return token.ciphertext[0..token.len];
        }
    };

    /// Characters one user may have: past it, `LinkAlt` is refused with the cap trigger's
    /// SQLSTATE (migration 3). Tests lower it, since the store holds far fewer rows.
    characters_per_user: u32 = characters_per_user_max,
    next_user: i64 = 1,
    /// The next `ListCharacters` is refused as canceled (57014), once.
    refuse_list: bool = false,
    /// The next `ChooseMain` is refused as canceled (57014), once.
    refuse_choose: bool = false,
    /// The next `RemoveCharacter` is refused as canceled (57014), once.
    refuse_remove: bool = false,
    /// The next `SetLabel` is refused as canceled (57014), once.
    refuse_label: bool = false,
    /// The next `SaveAccount` is refused as canceled (57014), once.
    refuse_account: bool = false,
    /// The next `SaveLeave` is refused as canceled (57014), once.
    refuse_leave: bool = false,
    /// The next audit log entry is refused as canceled (57014), once.
    refuse_audit: bool = false,
    /// The next admin page's read (the do-not-kick list or the availability overview) is
    /// refused as canceled (57014), once.
    refuse_view: bool = false,
    /// Audit log entries written, and the actor, subject (0 for none) and action of the last.
    audits: u32 = 0,
    audit_actor: i64 = 0,
    audit_subject: i64 = 0,
    audit_action: [bound_size_max]u8 = undefined,
    audit_action_len: u8 = 0,
    users: [users_max]User = @splat(.{}),
    characters: [characters_max]Character = @splat(.{}),
    /// The contact email rows (migration 10), one per user who asked; `user` 0 is free.
    contacts: [users_max]Contact = @splat(.{}),
    /// Confirmation emails queued, as `mail_admit` let them in.
    contact_mails: u32 = 0,
    /// The next contact statement is refused with this SQLSTATE, once.
    contact_refusal: ?*const [5]u8 = null,
    /// The last confirmation email queued, sealed as bound, so a test can open its link.
    last_mail: SealedMail = .{},

    tokens: [characters_max]Token = @splat(.{}),
    /// When set, every token store is refused with this SQLSTATE: a failing store.
    token_refusal: ?*const [5]u8 = null,

    /// The character `id`, which must exist, read only.
    fn characterRowConst(self: *const Users, id: i64) ?*const Character {
        assert(id > 0);
        for (&self.characters) |*row| if (row.id == id) {
            assert(row.user > 0);
            return row;
        };
        return null;
    }

    /// Whether user `a` comes before `b` on the do-not-kick list: by the leave's end, then
    /// by the main's name byte for byte, then by ID.
    fn leaveBefore(self: *const Users, a: *const User, b: *const User) bool {
        assert(a.leave_end != null and b.leave_end != null);
        assert(a.main > 0 and b.main > 0);
        if (a.leave_end.? != b.leave_end.?) return a.leave_end.? < b.leave_end.?;
        const a_name = self.characterRowConst(a.main).?.nameSlice();
        const b_name = self.characterRowConst(b.main).?.nameSlice();
        return switch (std.mem.order(u8, a_name, b_name)) {
            .lt => true,
            .gt => false,
            .eq => a.id < b.id,
        };
    }

    pub fn userRow(self: *Users, id: i64) ?*User {
        assert(id > 0);
        for (&self.users) |*row| if (row.id == id) return row;
        return null;
    }

    fn userRowConst(self: *const Users, id: i64) ?*const User {
        assert(id > 0);
        for (&self.users) |*row| if (row.id == id) return row;
        return null;
    }

    pub fn characterRow(self: *Users, id: i64) ?*Character {
        assert(id > 0);
        for (&self.characters) |*row| if (row.id == id) return row;
        return null;
    }

    pub fn tokenRow(self: *Users, character: i64) ?*Token {
        assert(character > 0);
        for (&self.tokens) |*row| if (row.character == character) {
            assert(row.len > 0 and row.stores > 0);
            return row;
        };
        return null;
    }

    /// Token rows held.
    pub fn tokenCount(self: *const Users) u32 {
        var count: u32 = 0;
        for (self.tokens) |row| count += @intFromBool(row.character > 0);
        assert(count <= characters_max);
        // A token goes with its character: never more tokens than characters.
        var characters: u32 = 0;
        for (self.characters) |row| characters += @intFromBool(row.id > 0);
        assert(count <= characters);
        return count;
    }

    /// Characters linked to `id`.
    pub fn countOf(self: *const Users, id: i64) u32 {
        assert(id > 0);
        var count: u32 = 0;
        for (self.characters) |row| count += @intFromBool(row.id > 0 and row.user == id);
        // A user with characters exists: the foreign key.
        assert(count == 0 or self.userRowConst(id) != null);
        return count;
    }

    /// Whether user `id` has as many characters as the cap's trigger allows.
    fn full(self: *const Users, id: i64) bool {
        assert(id > 0);
        assert(self.characters_per_user > 0 and self.characters_per_user <= characters_per_user_max);
        return self.countOf(id) >= self.characters_per_user;
    }

    /// Whether a free user row and a free character row are both left.
    fn hasRoom(self: *const Users) bool {
        var users_free: u32 = 0;
        for (self.users) |row| users_free += @intFromBool(row.id == 0);
        var characters_free: u32 = 0;
        for (self.characters) |row| characters_free += @intFromBool(row.id == 0);
        assert(users_free <= users_max and characters_free <= characters_max);
        return users_free > 0 and characters_free > 0;
    }

    pub fn newUser(self: *Users, main: i64) ?i64 {
        assert(main > 0);
        const row = for (&self.users) |*row| {
            if (row.id == 0) break row;
        } else return null;
        row.* = .{ .id = self.next_user, .main = main };
        self.next_user += 1;
        assert(self.next_user > row.id);
        return row.id;
    }

    pub fn link(self: *Users, id: i64, owner_of: i64, owner: []const u8, name: []const u8) bool {
        assert(id > 0 and owner_of > 0);
        assert(owner.len <= bound_size_max and name.len <= bound_size_max);
        const row = for (&self.characters) |*row| {
            if (row.id == 0) break row;
        } else return false;
        row.* = .{ .id = id, .user = owner_of, .owner_len = @intCast(owner.len), .name_len = @intCast(name.len) };
        @memcpy(row.owner[0..owner.len], owner);
        @memcpy(row.name[0..name.len], name);
        return true;
    }

    /// Deletes a character. When it was its user's main, their remaining character that
    /// comes first by name, byte for byte, then by ID, becomes the main, as `Unlink` does;
    /// with none left, the main is NULL, as the foreign key's ON DELETE SET NULL leaves it.
    fn unlink(self: *Users, row: *Character) void {
        assert(row.id > 0);
        const owner_of = row.user;
        const id = row.id;
        // The token row goes with its character: the foreign key's ON DELETE CASCADE.
        if (self.tokenRow(id)) |token| token.* = .{};
        row.* = .{};
        if (self.userRow(owner_of)) |owner| {
            if (owner.main == id) owner.main = self.firstByName(owner_of);
        }
        assert(self.characterRow(id) == null);
        assert(self.tokenRow(id) == null);
    }

    /// The ID of user `owner_of`'s character first by name, byte for byte, then by ID; 0
    /// when they have none.
    fn firstByName(self: *Users, owner_of: i64) i64 {
        assert(owner_of > 0);
        var first: ?*const Character = null;
        for (&self.characters) |*row| {
            if (row.id == 0 or row.user != owner_of) continue;
            const best = first orelse {
                first = row;
                continue;
            };
            const order = std.mem.order(u8, row.nameSlice(), best.nameSlice());
            if (order == .lt or (order == .eq and row.id < best.id)) first = row;
        }
        const found = first orelse return 0;
        // No character of theirs sorts before the one found.
        for (&self.characters) |*row| {
            if (row.id == 0 or row.user != owner_of) continue;
            assert(std.mem.order(u8, found.nameSlice(), row.nameSlice()) != .gt);
        }
        return found.id;
    }

    /// Labels character `id`, which must be linked, as `SetLabel` would: for a test's setup.
    pub fn setLabel(self: *Users, id: i64, label: []const u8) void {
        assert(label.len > 0 and label.len <= bound_size_max);
        const row = self.characterRow(id).?;
        @memcpy(row.label[0..label.len], label);
        row.label_len = @intCast(label.len);
        assert(std.mem.eql(u8, row.labelSlice().?, label));
    }

    /// Stores a token row for character `id`, as a login's store would: for a test to see
    /// it go with its character.
    pub fn plantToken(self: *Users, id: i64) void {
        assert(id > 0 and self.characterRow(id) != null);
        assert(self.tokenRow(id) == null);
        const row = for (&self.tokens) |*free| {
            if (free.character == 0) break free;
        } else unreachable; // A token row per character row: one is free.
        row.* = .{ .character = id, .len = 1, .stores = 1 };
        assert(self.tokenRow(id) != null);
    }
};

/// Migration 8's limits (src/storage/groups.zig): a group's name and its texts in bytes,
/// the groups an install holds and the places (memberships plus waiting requests) one
/// person holds, and the SQLSTATEs its triggers raise past them. Copies, since the
/// stand-in builds as a module of its own; the groups tests check they agree.
pub const group_name_size_max: u32 = 64;
pub const group_text_size_max: u32 = 240;
pub const groups_max: u32 = 2_048;
pub const group_places_per_user_max: u32 = 256;
/// Rows of the pilot's groups page's capped parts (src/live/group_list.zig).
pub const groups_page_rows_max: u32 = 64;
/// A copy of the users admin list's rows a page (src/admin/user_reads.zig checks it).
pub const admin_rows_max: u32 = 64;
pub const groups_full_sqlstate = "UG001";
pub const group_places_full_sqlstate = "UG002";

/// The group statements (src/storage/groups.zig), told apart by their first CTE's name:
/// each begins "WITH group_<action> AS (".
pub const GroupAction = enum(u8) { create, edit, delete, join, ask, cancel, leave, approve, refuse, add, remove, lead, unlead };

/// The action a group statement's SQL names, or null for any other text.
fn groupActionOf(text: []const u8) ?GroupAction {
    const prefix = "WITH group_";
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    const rest = text[prefix.len..];
    const end = std.mem.find(u8, rest, " AS (") orelse return null;
    const action = std.meta.stringToEnum(GroupAction, rest[0..end]) orelse return null;
    assert(end > 0);
    assert(std.mem.eql(u8, rest[0..end], @tagName(action)));
    return action;
}

/// The groups, their members and their waiting requests (migration 8), shared by every
/// connection to one stand-in database. An ID of 0 is a free row. Each group's name is
/// unique ignoring ASCII case: Postgres's lower() folds more, which no test relies on.
pub const Groups = struct {
    pub const rows_max: u32 = 8;
    pub const members_max: u32 = 32;
    pub const requests_max: u32 = 16;

    pub const Kind = enum(u8) { open, request, hidden };

    pub const Group = struct {
        id: i64 = 0,
        kind: Kind = .open,
        name: [group_name_size_max]u8 = undefined,
        name_len: u8 = 0,
        description: [group_text_size_max]u8 = undefined,
        description_len: u8 = 0,

        pub fn nameSlice(group: *const Group) []const u8 {
            assert(group.id > 0);
            assert(group.name_len > 0 and group.name_len <= group_name_size_max);
            return group.name[0..group.name_len];
        }

        pub fn descriptionSlice(group: *const Group) []const u8 {
            assert(group.id > 0);
            assert(group.description_len <= group_text_size_max);
            return group.description[0..group.description_len];
        }
    };

    /// `order` numbers rows as they were made, which the admin reads take for joined_at and
    /// asked_at.
    pub const Member = struct { group: i64 = 0, user: i64 = 0, leader: bool = false, order: u32 = 0 };

    pub const Request = struct {
        group: i64 = 0,
        user: i64 = 0,
        note: [group_text_size_max]u8 = undefined,
        note_len: u8 = 0,
        order: u32 = 0,

        pub fn noteSlice(request: *const Request) []const u8 {
            assert(request.group > 0 and request.user > 0);
            assert(request.note_len <= group_text_size_max);
            return request.note[0..request.note_len];
        }
    };

    /// Groups the install may hold and places one person may hold: past either, an insert
    /// is refused with its trigger's SQLSTATE. Tests lower them, since the store holds far
    /// fewer rows.
    groups_cap: u32 = groups_max,
    places_per_user: u32 = group_places_per_user_max,
    next_group: i64 = 1,
    /// The next group statement is refused as canceled (57014), once.
    refuse_change: bool = false,
    /// The next admin read (src/admin/group_reads.zig) is refused as canceled, once.
    refuse_read: bool = false,
    /// The last `order` given to a member or a request.
    made: u32 = 0,
    groups: [rows_max]Group = @splat(.{}),
    members: [members_max]Member = @splat(.{}),
    requests: [requests_max]Request = @splat(.{}),

    pub fn groupRow(self: *Groups, id: i64) ?*Group {
        assert(id > 0);
        for (&self.groups) |*row| if (row.id == id) {
            assert(row.name_len > 0); // A group in use has its name.
            return row;
        };
        return null;
    }

    pub fn memberRow(self: *Groups, group: i64, user: i64) ?*Member {
        assert(group > 0 and user > 0);
        assert(self.next_group > group);
        for (&self.members) |*row| if (row.group == group and row.user == user) return row;
        return null;
    }

    pub fn requestRow(self: *Groups, group: i64, user: i64) ?*Request {
        assert(group > 0 and user > 0);
        assert(self.next_group > group);
        for (&self.requests) |*row| if (row.group == group and row.user == user) return row;
        return null;
    }

    /// Rows in use: groups, members, requests.
    pub fn counts(self: *const Groups) [3]u32 {
        var result: [3]u32 = @splat(0);
        for (&self.groups) |*row| result[0] += @intFromBool(row.id != 0);
        for (self.members) |row| result[1] += @intFromBool(row.group != 0);
        for (self.requests) |row| result[2] += @intFromBool(row.group != 0);
        assert(result[0] <= rows_max and result[1] <= members_max);
        assert(result[2] <= requests_max);
        return result;
    }

    /// The places `user` holds outside group `except`, as migration 8's trigger counts.
    fn placesOf(self: *const Groups, user: i64, except: i64) u32 {
        assert(user > 0 and except > 0);
        var count: u32 = 0;
        for (self.members) |row| count += @intFromBool(row.user == user and row.group != except);
        for (self.requests) |row| count += @intFromBool(row.user == user and row.group != except);
        assert(count <= members_max + requests_max);
        return count;
    }

    /// Whether another group than `except` (0 for none) has `name`, ignoring ASCII case.
    fn nameTaken(self: *const Groups, name: []const u8, except: i64) bool {
        assert(name.len > 0);
        assert(except >= 0);
        for (&self.groups) |*row| {
            if (row.id == 0 or row.id == except) continue;
            if (std.ascii.eqlIgnoreCase(row.nameSlice(), name)) return true;
        }
        return false;
    }

    /// A free row of `rows`, whose `field` is 0 when free.
    fn free(comptime T: type, comptime field: []const u8, rows: []T) ?*T {
        comptime assert(@hasField(T, field));
        assert(rows.len > 0);
        for (rows) |*row| if (@field(row, field) == 0) return row;
        return null;
    }

    /// Deletes `user`'s request to `group`, if any; whether there was one.
    fn dropRequest(self: *Groups, group: i64, user: i64) bool {
        const row = self.requestRow(group, user) orelse return false;
        row.* = .{};
        assert(self.requestRow(group, user) == null);
        return true;
    }

    /// Makes `user` a member of `group`, as an INSERT into group_members does, after the
    /// places trigger; the caller has checked the group exists and the user isn't in it.
    fn join(self: *Groups, users: *Users, group: i64, user: i64) ?*const [5]u8 {
        assert(self.memberRow(group, user) == null);
        assert(self.groupRow(group) != null);
        if (self.placesOf(user, group) >= self.places_per_user) return group_places_full_sqlstate;
        if (users.userRowConst(user) == null) return "23503";
        const row = free(Member, "group", &self.members) orelse return "53100";
        self.made += 1;
        row.* = .{ .group = group, .user = user, .order = self.made };
        return null;
    }

    /// Deletes group `id` with its members and requests, as its foreign keys cascade.
    fn drop(self: *Groups, id: i64) void {
        const row = self.groupRow(id).?;
        row.* = .{};
        for (&self.members) |*member| if (member.group == id) {
            member.* = .{};
        };
        for (&self.requests) |*request| if (request.group == id) {
            request.* = .{};
        };
        assert(self.groupRow(id) == null);
        assert(self.counts()[0] < rows_max);
    }
};

/// The groups admin reads (src/admin/group_reads.zig), the pilot's groups page read
/// (src/live/group_list.zig) and the users admin reads (src/admin/user_reads.zig), told
/// apart by their first CTE's name.
pub const GroupRead = enum(u8) { groups, group, requests, person, member, users, user };

fn groupReadOf(text: []const u8) ?GroupRead {
    const known = [_]struct { start: []const u8, read: GroupRead }{
        .{ .start = "WITH admin_groups AS (", .read = .groups },
        .{ .start = "WITH admin_group AS (", .read = .group },
        .{ .start = "WITH admin_requests AS (", .read = .requests },
        .{ .start = "WITH admin_person AS (", .read = .person },
        .{ .start = "WITH member_groups AS (", .read = .member },
        .{ .start = "WITH admin_users AS (", .read = .users },
        .{ .start = "WITH admin_user AS (", .read = .user },
    };
    assert(text.len > 0);
    for (known) |each| {
        assert(std.mem.endsWith(u8, each.start, " AS ("));
        if (std.mem.startsWith(u8, text, each.start)) return each.read;
    }
    return null;
}

/// Whether `user` holds a character whose name starts with `search`, ASCII case ignored, as
/// `starts_with(lower(name), lower(search))` answers for the names EVE allows; an empty
/// search matches everyone.
fn userMatches(users: *const Users, user: i64, search: []const u8) bool {
    assert(user > 0);
    assert(search.len <= bound_size_max);
    if (search.len == 0) return true;
    for (&users.characters) |*row| {
        if (row.id == 0 or row.user != user) continue;
        if (std.ascii.startsWithIgnoreCase(row.nameSlice(), search)) return true;
    }
    return false;
}

/// The name of `user`'s main, or null when they have none.
fn mainNameOf(users: *const Users, user: i64) ?[]const u8 {
    assert(user > 0);
    const row = users.userRowConst(user) orelse return null;
    if (row.main == 0) return null;
    const name = users.characterRowConst(row.main).?.nameSlice();
    assert(name.len > 0);
    return name;
}

/// Sorts `items` in place by `before`, as the reads' ORDER BY does; the stores are small.
fn sortBy(comptime T: type, items: []T, context: anytype, comptime before: fn (@TypeOf(context), T, T) bool) void {
    assert(items.len <= 64);
    if (items.len < 2) return;
    for (1..items.len) |start| {
        assert(start < items.len);
        var at = start;
        while (at > 0 and before(context, items[at], items[at - 1])) : (at -= 1) {
            std.mem.swap(T, &items[at], &items[at - 1]);
        }
    }
}

/// A group statement's bound values, by the parameters its action takes.
const GroupBound = struct {
    action: GroupAction,
    actor: i64,
    admin: bool = false,
    group: i64 = 0,
    subject: i64 = 0,
    /// create and edit: the name, description and kind; ask: the note first.
    texts: [3][]const u8 = @splat(""),
};

/// What a group statement answers: its one row, or the SQLSTATE that refused it.
const GroupAnswer = union(enum) {
    row: struct { found: bool, allowed: bool, changed: i64 },
    refused: *const [5]u8,
};

/// Whether `text` passes migration 8's check on a name (`name` true, 1 to its longest) or a
/// description or note (0 to its longest): no outer spaces, and no '[[:cntrl:]]' character.
fn groupTextAllowed(text: []const u8, name: bool) bool {
    const size_max = if (name) group_name_size_max else group_text_size_max;
    assert(size_max <= 255);
    if (text.len > size_max or (name and text.len == 0)) return false;
    if (std.mem.trim(u8, text, " ").len != text.len) return false;
    return auditDetailAllowed(text);
}

/// Writes an audit-log entry for a group change, as each statement's `logged` CTE does.
fn groupAudit(users: *Users, actor: i64, comptime action: []const u8) void {
    comptime assert(auditActionAllowed(action));
    assert(actor > 0);
    users.audits += 1;
    users.audit_actor = actor;
    @memcpy(users.audit_action[0..action.len], action);
    users.audit_action_len = action.len;
}

/// A group statement, against the stores, as Postgres would run it: every check before any
/// change, so a refused statement changes nothing.
fn applyGroup(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.actor > 0);
    assert(bound.action == .create or bound.group > 0);
    if (groups.refuse_change) {
        groups.refuse_change = false;
        return .{ .refused = "57014" };
    }
    return switch (bound.action) {
        .create => groupCreate(groups, users, bound),
        .edit, .delete => groupEdit(groups, users, bound),
        .join, .ask, .cancel, .leave => groupSelf(groups, users, bound),
        .approve, .refuse => groupDecide(groups, users, bound),
        .add, .remove, .lead, .unlead => groupManage(groups, users, bound),
    };
}

fn groupCreate(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.action == .create);
    assert(bound.group == 0);
    if (!bound.admin) return .{ .row = .{ .found = true, .allowed = false, .changed = 0 } };
    if (groups.counts()[0] >= groups.groups_cap) return .{ .refused = groups_full_sqlstate };
    const kind = std.meta.stringToEnum(Groups.Kind, bound.texts[2]) orelse return .{ .refused = "23514" };
    if (!groupTextAllowed(bound.texts[0], true) or !groupTextAllowed(bound.texts[1], false)) return .{ .refused = "23514" };
    if (groups.nameTaken(bound.texts[0], 0)) return .{ .refused = "23505" };
    const row = Groups.free(Groups.Group, "id", &groups.groups) orelse return .{ .refused = "53100" };
    row.* = .{ .id = groups.next_group, .kind = kind, .name_len = @intCast(bound.texts[0].len), .description_len = @intCast(bound.texts[1].len) };
    @memcpy(row.name[0..row.name_len], bound.texts[0]);
    @memcpy(row.description[0..row.description_len], bound.texts[1]);
    groups.next_group += 1;
    groupAudit(users, bound.actor, "group.create");
    return .{ .row = .{ .found = true, .allowed = true, .changed = row.id } };
}

fn groupEdit(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.action == .edit or bound.action == .delete);
    const row = groups.groupRow(bound.group) orelse return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    if (!groupVisible(groups, row, bound.actor, bound.admin)) return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    if (!bound.admin) return .{ .row = .{ .found = true, .allowed = false, .changed = 0 } };
    if (bound.action == .delete) {
        groups.drop(bound.group);
        groupAudit(users, bound.actor, "group.delete");
        return .{ .row = .{ .found = true, .allowed = true, .changed = 1 } };
    }
    const kind = std.meta.stringToEnum(Groups.Kind, bound.texts[2]) orelse return .{ .refused = "23514" };
    if (!groupTextAllowed(bound.texts[0], true) or !groupTextAllowed(bound.texts[1], false)) return .{ .refused = "23514" };
    if (groups.nameTaken(bound.texts[0], row.id)) return .{ .refused = "23505" };
    row.kind = kind;
    row.name_len = @intCast(bound.texts[0].len);
    @memcpy(row.name[0..row.name_len], bound.texts[0]);
    row.description_len = @intCast(bound.texts[1].len);
    @memcpy(row.description[0..row.description_len], bound.texts[1]);
    if (kind == .hidden) for (&groups.requests) |*request| if (request.group == row.id) {
        request.* = .{};
    };
    groupAudit(users, bound.actor, "group.edit");
    assert(row.id == bound.group);
    return .{ .row = .{ .found = true, .allowed = true, .changed = 1 } };
}

/// join, ask, cancel and leave: the actor on their own behalf.
fn groupSelf(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.subject == 0);
    const user = bound.actor;
    const row = groups.groupRow(bound.group) orelse return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    if (!groupVisible(groups, row, bound.actor, bound.admin)) return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    const member = groups.memberRow(row.id, user) != null;
    const allowed = switch (bound.action) {
        .join => row.kind == .open,
        .ask => row.kind == .request and !member,
        .cancel, .leave => true,
        else => unreachable,
    };
    if (!allowed) return .{ .row = .{ .found = true, .allowed = false, .changed = 0 } };
    var changed: i64 = 0;
    switch (bound.action) {
        .join => {
            if (!member) {
                if (groups.join(users, row.id, user)) |code| return .{ .refused = code };
                groupAudit(users, user, "group.join");
                changed = 1;
            }
            _ = groups.dropRequest(row.id, user);
        },
        .ask => if (groups.requestRow(row.id, user) == null) {
            if (groups.placesOf(user, row.id) >= groups.places_per_user) return .{ .refused = group_places_full_sqlstate };
            if (!groupTextAllowed(bound.texts[0], false)) return .{ .refused = "23514" };
            if (users.userRowConst(user) == null) return .{ .refused = "23503" };
            const request = Groups.free(Groups.Request, "group", &groups.requests) orelse return .{ .refused = "53100" };
            groups.made += 1;
            request.* = .{ .group = row.id, .user = user, .note_len = @intCast(bound.texts[0].len), .order = groups.made };
            @memcpy(request.note[0..request.note_len], bound.texts[0]);
            changed = 1;
        },
        .cancel => changed = @intFromBool(groups.dropRequest(row.id, user)),
        .leave => if (groups.memberRow(row.id, user)) |gone| {
            gone.* = .{};
            groupAudit(users, user, "group.leave");
            changed = 1;
        },
        else => unreachable,
    }
    assert(changed == 0 or changed == 1);
    return .{ .row = .{ .found = true, .allowed = true, .changed = changed } };
}

/// Whether `group` shows to `actor`, as each statement's first CTE reads it: not hidden,
/// the actor in it, or (`admin`) the permission. A group that doesn't is not found.
fn groupVisible(groups: *Groups, group: *const Groups.Group, actor: i64, admin: bool) bool {
    assert(group.id > 0 and actor > 0);
    assert(groups.groupRow(group.id) == group);
    return group.kind != .hidden or admin or groups.memberRow(group.id, actor) != null;
}

/// Whether `actor` is a leader of `group`, as each statement's leader check reads it.
fn groupLeader(groups: *Groups, group: i64, actor: i64) bool {
    assert(group > 0 and actor > 0);
    const member = groups.memberRow(group, actor) orelse return false;
    assert(member.user == actor);
    return member.leader;
}

/// approve and refuse: a leader of the group or the permission, never in a hidden group.
fn groupDecide(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.action == .approve or bound.action == .refuse);
    assert(bound.subject > 0);
    const row = groups.groupRow(bound.group) orelse return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    if (!groupVisible(groups, row, bound.actor, bound.admin)) return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    const allowed = row.kind != .hidden and (bound.admin or groupLeader(groups, row.id, bound.actor));
    if (!allowed) return .{ .row = .{ .found = true, .allowed = false, .changed = 0 } };
    if (groups.requestRow(row.id, bound.subject) == null) return .{ .row = .{ .found = true, .allowed = true, .changed = 0 } };
    var changed: i64 = 1;
    if (bound.action == .approve) {
        if (groups.memberRow(row.id, bound.subject) == null) {
            if (groups.join(users, row.id, bound.subject)) |code| return .{ .refused = code };
            groupAudit(users, bound.actor, "group.approve");
        } else changed = 0;
    } else groupAudit(users, bound.actor, "group.refuse");
    const dropped = groups.dropRequest(row.id, bound.subject);
    assert(dropped);
    return .{ .row = .{ .found = true, .allowed = true, .changed = changed } };
}

/// add, remove, lead and unlead: the permission, or for remove a leader of the group
/// removing someone who isn't one.
fn groupManage(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.subject > 0);
    assert(bound.action == .add or bound.action == .remove or bound.action == .lead or bound.action == .unlead);
    const row = groups.groupRow(bound.group) orelse return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    if (!groupVisible(groups, row, bound.actor, bound.admin)) return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    const member = groups.memberRow(row.id, bound.subject);
    const target_leader = if (member) |held| held.leader else false;
    const allowed = bound.admin or (bound.action == .remove and groupLeader(groups, row.id, bound.actor) and !target_leader);
    if (!allowed) return .{ .row = .{ .found = true, .allowed = false, .changed = 0 } };
    var changed: i64 = 0;
    switch (bound.action) {
        .add => if (member == null) {
            if (groups.join(users, row.id, bound.subject)) |code| return .{ .refused = code };
            _ = groups.dropRequest(row.id, bound.subject);
            groupAudit(users, bound.actor, "group.add");
            changed = 1;
        } else {
            _ = groups.dropRequest(row.id, bound.subject);
        },
        .remove => if (member) |gone| {
            gone.* = .{};
            groupAudit(users, bound.actor, "group.remove");
            changed = 1;
        },
        .lead, .unlead => if (member) |held| {
            const lead = bound.action == .lead;
            if (held.leader != lead) {
                held.leader = lead;
                if (lead) groupAudit(users, bound.actor, "group.leader_give") else groupAudit(users, bound.actor, "group.leader_take");
                changed = 1;
            }
        },
        else => unreachable,
    }
    assert(changed == 0 or changed == 1);
    return .{ .row = .{ .found = true, .allowed = true, .changed = changed } };
}

pub const StandIn = struct {
    options: Options,
    /// The schema's version, shared by every connection to the same stand-in database.
    schema: *u32,
    state: State = .startup,
    /// client-first-message-bare, then server-first, kept for the signatures.
    first_bare: [scram_size_max]u8 = undefined,
    first_bare_length: u32 = 0,
    server_first: [scram_size_max]u8 = undefined,
    server_first_length: u32 = 0,
    /// Logins and queries answered, for the caller's checks.
    logins: u32 = 0,
    queries: u32 = 0,
    /// The extended query the last Parse named, answered on its Sync, and the key ID the
    /// token check's insert bound.
    extended: Extended = .unknown,
    bound_key_id: i16 = -1,
    /// The login's statements' store, if this database keeps one, and the values the last
    /// Bind of one of them named.
    users: ?*Users = null,
    bound: [bound_max][bound_size_max]u8 = undefined,
    bound_len: [bound_max]?u8 = @splat(null),
    /// The group statements' store, if this database keeps one (with `users`), and the
    /// action the last Parse of one named.
    groups: ?*Groups = null,
    group_action: GroupAction = .create,
    group_read: GroupRead = .groups,
    /// The last token store's Bind, for its Sync; `character` is 0 when none is waiting.
    bound_token: Users.Token = .{},
    /// The last contact statement's Bind: its user, and the address and hash a set binds
    /// or the nonce a confirmation does.
    bound_contact: ContactBound = .{},

    pub fn init(options: Options, schema: *u32) StandIn {
        assert(options.password.len > 0 and options.user.len > 0);
        assert(options.iterations >= 4096);
        return .{ .options = options, .schema = schema };
    }

    /// Answers every whole message at the front of `input` into `out`, and returns the
    /// bytes it took. After a FATAL answer it takes everything and answers nothing.
    pub fn feed(self: *StandIn, input: []const u8, out: *Output) Error!u32 {
        assert(out.open_at == null);
        var taken: u32 = 0;
        // Each message is at least four bytes long.
        var messages: u32 = 0;
        while (messages <= input.len / 4) : (messages += 1) {
            if (self.state == .closed) return @intCast(input.len);
            const rest = input[taken..];
            const size = try messageSize(rest, self.state == .startup) orelse break;
            try self.answer(rest[0..size], out);
            taken += size;
        }
        assert(taken <= input.len);
        return taken;
    }

    fn answer(self: *StandIn, whole: []const u8, out: *Output) Error!void {
        assert(whole.len >= 4);
        assert(self.state != .closed);
        switch (self.state) {
            .startup => return self.startup(whole[4..], out),
            .sasl_initial => return self.saslInitial(whole, out),
            .sasl_response => return self.saslResponse(whole, out),
            .ready => return self.query(whole, out),
            .closed => unreachable,
        }
    }

    fn startup(self: *StandIn, body: []const u8, out: *Output) Error!void {
        assert(self.state == .startup);
        if (body.len < 5) return error.Malformed;
        if (std.mem.readInt(i32, body[0..4], .big) != protocol_version) return error.Malformed;
        var user: []const u8 = "";
        var database: []const u8 = "";
        var reader: Reader = .{ .body = body[4..] };
        var pairs: u32 = 0;
        while (pairs < 16) : (pairs += 1) {
            const name = try reader.string();
            if (name.len == 0) break;
            const value = try reader.string();
            if (std.mem.eql(u8, name, "user")) user = value;
            if (std.mem.eql(u8, name, "database")) database = value;
        }
        if (!std.mem.eql(u8, user, self.options.user) or !std.mem.eql(u8, database, self.options.database)) {
            return self.fatal(out, "28000", "role or database does not exist");
        }
        try out.message('R', "\x00\x00\x00\x0aSCRAM-SHA-256\x00\x00");
        self.state = .sasl_initial;
        assert(pairs <= 16);
    }

    fn saslInitial(self: *StandIn, whole: []const u8, out: *Output) Error!void {
        assert(self.state == .sasl_initial);
        if (whole[0] != 'p') return error.Malformed;
        var reader: Reader = .{ .body = whole[5..] };
        if (!std.mem.eql(u8, try reader.string(), "SCRAM-SHA-256")) return error.Malformed;
        const length = try reader.int32();
        const first = try reader.take(length);
        // "n,,n=<user>,r=<nonce>": no channel binding, and the user from the startup message.
        if (!std.mem.startsWith(u8, first, "n,,") or first.len - 3 > scram_size_max) return error.Malformed;
        const bare = first[3..];
        const nonce_at = std.mem.find(u8, bare, ",r=") orelse return error.Malformed;
        const client_nonce = bare[nonce_at + 3 ..];
        @memcpy(self.first_bare[0..bare.len], bare);
        self.first_bare_length = @intCast(bare.len);
        var salt_text: [base64.Encoder.calcSize(16)]u8 = undefined;
        _ = base64.Encoder.encode(&salt_text, &self.options.salt);
        const server_first = std.fmt.bufPrint(&self.server_first, "r={s}{s},s={s},i={d}", .{
            client_nonce, self.options.server_nonce, salt_text, self.options.iterations,
        }) catch return error.Malformed;
        self.server_first_length = @intCast(server_first.len);
        try out.begin('R');
        try out.int(i32, 11);
        try out.bytes(server_first);
        out.finish();
        self.state = .sasl_response;
        assert(self.server_first_length > self.first_bare_length - nonce_at);
    }

    fn saslResponse(self: *StandIn, whole: []const u8, out: *Output) Error!void {
        assert(self.state == .sasl_response);
        if (whole[0] != 'p') return error.Malformed;
        const final = whole[5..];
        const proof_at = std.mem.find(u8, final, ",p=") orelse return error.Malformed;
        const without_proof = final[0..proof_at];
        var proof: [key_size]u8 = undefined;
        const proof_text = final[proof_at + 3 ..];
        if (proof_text.len != base64.Encoder.calcSize(key_size)) return error.Malformed;
        base64.Decoder.decode(&proof, proof_text) catch return error.Malformed;
        var auth_buffer: [3 * scram_size_max]u8 = undefined;
        const auth_message = std.fmt.bufPrint(&auth_buffer, "{s},{s},{s}", .{
            self.first_bare[0..self.first_bare_length], self.server_first[0..self.server_first_length], without_proof,
        }) catch return error.Malformed;
        const keys = self.signatures(auth_message);
        if (!std.mem.eql(u8, &proof, &keys.proof)) return self.fatal(out, "28P01", "password authentication failed");
        var signature_text: [base64.Encoder.calcSize(key_size)]u8 = undefined;
        _ = base64.Encoder.encode(&signature_text, &keys.server_signature);
        try out.begin('R');
        try out.int(i32, 12);
        try out.bytes("v=");
        try out.bytes(&signature_text);
        out.finish();
        try out.message('R', "\x00\x00\x00\x00");
        try out.message('S', "server_version\x0018.1\x00");
        try out.message('K', "\x00\x00\x00\x2a\x00\x00\x00\x07");
        try out.ready();
        self.state = .ready;
        self.logins += 1;
        assert(self.logins > 0);
    }

    const Keys = struct { proof: [key_size]u8, server_signature: [key_size]u8 };

    /// The proof the client must send for `auth_message`, and the signature the server
    /// answers with (RFC 5802).
    fn signatures(self: *const StandIn, auth_message: []const u8) Keys {
        assert(auth_message.len > 0);
        assert(self.options.iterations >= 4096);
        var salted: [key_size]u8 = undefined;
        if (self.options.salted) |worked_out| salted = worked_out.* else saltedPassword(&self.options, &salted);
        var client_key: [key_size]u8 = undefined;
        HmacSha256.create(&client_key, "Client Key", &salted);
        var stored_key: [key_size]u8 = undefined;
        Sha256.hash(&client_key, &stored_key, .{});
        var client_signature: [key_size]u8 = undefined;
        HmacSha256.create(&client_signature, auth_message, &stored_key);
        var keys: Keys = undefined;
        for (&keys.proof, client_key, client_signature) |*byte, key, signature| byte.* = key ^ signature;
        var server_key: [key_size]u8 = undefined;
        HmacSha256.create(&server_key, "Server Key", &salted);
        HmacSha256.create(&keys.server_signature, auth_message, &server_key);
        assert(!std.mem.eql(u8, &keys.proof, &keys.server_signature));
        return keys;
    }

    fn query(self: *StandIn, whole: []const u8, out: *Output) Error!void {
        assert(self.state == .ready);
        assert(whole.len >= 5);
        switch (whole[0]) {
            'Q' => {
                self.queries += 1;
                var reader: Reader = .{ .body = whole[5..] };
                return self.simple(try reader.string(), out);
            },
            // Parse names the query; the rest of it is answered on Sync.
            'P' => {
                var reader: Reader = .{ .body = whole[5..] };
                _ = try reader.string(); // The statement's name.
                const text = try reader.string();
                self.extended = extendedOf(text);
                if (groupActionOf(text)) |action| {
                    self.extended = .group_change;
                    self.group_action = action;
                }
                if (groupReadOf(text)) |which| {
                    self.extended = .group_read;
                    self.group_read = which;
                }
            },
            'B' => {
                if (self.extended == .insert_check) self.bound_key_id = try bindFirstInt2(whole[5..]);
                switch (self.extended) {
                    .find_character, .create_user, .link_alt, .unlink, .name_main, .list_characters, .choose_main, .remove_character, .set_label, .read_account, .save_account, .read_leave, .save_leave, .append_audit, .list_leaves, .list_availability, .group_change, .group_read => try self.bind(whole[5..]),
                    .store_token => try self.bindToken(whole[5..]),
                    .read_contact, .set_contact, .read_pending, .confirm_contact, .remove_contact => try self.bindContact(whole[5..]),
                    else => {},
                }
            },
            'D', 'E', 'H' => {},
            'S' => {
                self.queries += 1;
                return switch (self.extended) {
                    .migration_read => self.read(out),
                    .keys_in_use, .checks, .insert_check, .sweep_batch => self.tokens(out),
                    .find_character, .create_user, .link_alt, .unlink, .name_main, .list_characters, .choose_main, .remove_character, .set_label, .read_account, .save_account, .read_leave, .save_leave, .append_audit, .list_leaves, .list_availability => self.login(out),
                    .store_token => self.storeToken(out),
                    .group_change => self.groupChange(out),
                    .group_read => self.groupRead(out),
                    .read_contact, .set_contact, .read_pending, .confirm_contact, .remove_contact => self.contact(out),
                    .unknown => {
                        try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
                        try out.ready();
                    },
                };
            },
            'X' => self.state = .closed,
            else => return error.Malformed,
        }
        assert(self.state == .ready or self.state == .closed);
    }

    fn simple(self: *StandIn, text: []const u8, out: *Output) Error!void {
        assert(self.state == .ready);
        if (std.mem.startsWith(u8, text, "CREATE TABLE IF NOT EXISTS schema_migrations")) {
            // The table, the hash column's check and the hashes' backfill, as Postgres tags them.
            try out.message('C', "CREATE TABLE\x00");
            try out.message('C', "DO\x00");
            try out.message('C', "UPDATE 0\x00");
        } else if (std.mem.find(u8, text, "INSERT INTO schema_migrations") != null) {
            self.schema.* += 1;
            try out.message('C', "INSERT 0 1\x00");
        } else if (std.mem.eql(u8, text, "SELECT 1")) {
            try out.message('T', "\x00\x01?column?\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x17\x00\x04\xff\xff\xff\xff\x00\x00");
            try out.message('D', "\x00\x01\x00\x00\x00\x011");
            try out.message('C', "SELECT 1\x00");
        } else {
            try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
        }
        try out.ready();
        assert(out.length >= 6);
    }

    /// The migrator's read: the highest version and the count, both the schema's version,
    /// and the changed step the options name, if any.
    fn read(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        const version = self.schema.*;
        try out.message('1', "");
        try out.message('2', "");
        try out.message('T', "\x00\x03max\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x17\x00\x04\xff\xff\xff\xff\x00\x01" ++
            "count\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01" ++
            "min\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x17\x00\x04\xff\xff\xff\xff\x00\x01");
        try out.begin('D');
        try out.int(i16, 3);
        try out.int(i32, 4);
        try out.int(i32, @intCast(version));
        try out.int(i32, 8);
        try out.int(i64, version);
        if (self.options.changed) |changed| {
            try out.int(i32, 4);
            try out.int(i32, @intCast(changed));
        } else {
            try out.int(i32, -1);
        }
        out.finish();
        try out.message('C', "SELECT 1\x00");
        try out.ready();
        assert(self.schema.* == version);
    }

    /// The token check's and the sweep's queries: the reads find nothing, and an insert
    /// returns the key ID it bound.
    fn tokens(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        assert(self.extended != .migration_read and self.extended != .unknown);
        const column = "\x00\x00\x00\x00\x00\x00\x00";
        const int2 = "\x00\x00\x00\x15\x00\x02\xff\xff\xff\xff\x00\x01";
        const int8 = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
        const bytea = "\x00\x00\x00\x11\xff\xff\xff\xff\xff\xff\x00\x01";
        const sealed = "version" ++ column ++ int2 ++ "key_id" ++ column ++ int2 ++
            "nonce" ++ column ++ bytea ++ "tag" ++ column ++ bytea ++ "ciphertext" ++ column ++ bytea;
        try out.message('1', "");
        try out.message('2', "");
        switch (self.extended) {
            .keys_in_use => try out.message('T', "\x00\x01key_id" ++ column ++ int2),
            .checks => try out.message('T', "\x00\x05" ++ sealed),
            .sweep_batch => try out.message('T', "\x00\x06character_id" ++ column ++ int8 ++ sealed),
            .insert_check => {
                try out.message('T', "\x00\x01key_id" ++ column ++ int2);
                try out.begin('D');
                try out.int(i16, 1);
                try out.int(i32, 2);
                try out.int(i16, self.bound_key_id);
                out.finish();
            },
            else => unreachable, // `query` sends only the token statements here.
        }
        try out.message('C', if (self.extended == .insert_check) "INSERT 0 1\x00" else "SELECT 0\x00");
        try out.ready();
        self.extended = .unknown;
    }

    /// Keeps a login statement's Bind values, for its Sync.
    fn bind(self: *StandIn, body: []const u8) Error!void {
        assert(self.extended != .unknown);
        var values: [bound_max]?[]const u8 = @splat(null);
        const count = try bindValues(body, &values);
        self.bound_len = @splat(null);
        for (values[0..count], 0..) |value, at| {
            const bytes = value orelse continue;
            if (bytes.len > bound_size_max) return error.Malformed;
            @memcpy(self.bound[at][0..bytes.len], bytes);
            self.bound_len[at] = @intCast(bytes.len);
        }
        assert(count == bound_max or self.bound_len[count] == null);
    }

    /// Keeps a token store's Bind values, for its Sync: the character, the key ID and the
    /// sealed parts, each its binary type at its length.
    fn bindToken(self: *StandIn, body: []const u8) Error!void {
        assert(self.extended == .store_token);
        self.bound_token = .{};
        var values: [store_parameters]?[]const u8 = @splat(null);
        if (try bindValues(body, &values) != store_parameters) return error.Malformed;
        var lengths: [store_parameters]usize = undefined;
        for (values, &lengths) |value, *length| length.* = (value orelse return error.Malformed).len;
        if (lengths[0] != 8 or lengths[1] != 2 or lengths[2] != 2) return error.Malformed;
        if (lengths[3] != 24 or lengths[4] != 16) return error.Malformed;
        if (lengths[5] == 0 or lengths[5] > token_bytes_max) return error.Malformed;
        const character = std.mem.readInt(i64, values[0].?[0..8], .big);
        if (character <= 0) return error.Malformed;
        const token = &self.bound_token;
        token.* = .{
            .character = character,
            .version = std.mem.readInt(i16, values[1].?[0..2], .big),
            .key_id = std.mem.readInt(i16, values[2].?[0..2], .big),
            .len = @intCast(lengths[5]),
        };
        @memcpy(&token.nonce, values[3].?);
        @memcpy(&token.tag, values[4].?);
        @memcpy(token.ciphertext[0..token.len], values[5].?);
        assert(std.mem.eql(u8, token.ciphertextSlice(), values[5].?));
    }

    /// A token store, against the store: the character's row replaced, or a new one. A
    /// character Postgres doesn't hold breaks the foreign key (23503).
    fn storeToken(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        assert(self.extended == .store_token);
        self.extended = .unknown;
        const store = self.users orelse {
            try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
            return out.ready();
        };
        try out.message('1', "");
        try out.message('2', "");
        try out.message('n', "");
        const bound = self.bound_token;
        self.bound_token = .{};
        // A Sync with no Bind of its own: Postgres would refuse the unbound portal.
        if (bound.character == 0) return error.Malformed;
        const refused: ?*const [5]u8 = refused: {
            if (store.token_refusal) |code| break :refused code;
            if (store.characterRow(bound.character) == null) break :refused "23503";
            const row = store.tokenRow(bound.character) orelse for (&store.tokens) |*free| {
                if (free.character == 0) break free;
            } else break :refused "53100";
            const stores = row.stores;
            row.* = bound;
            row.stores = stores + 1;
            break :refused null;
        };
        if (refused) |code| {
            try out.begin('E');
            try out.string("SERROR");
            try out.bytes("C");
            try out.string(code);
            try out.bytes("Mrefused\x00\x00");
            out.finish();
        } else try out.message('C', "INSERT 0 1\x00");
        try out.ready();
        assert(self.extended == .unknown and self.bound_token.character == 0);
    }

    /// Keeps a contact statement's Bind values, for its Sync: the user, then for a set the
    /// sealed address and the token's hash, for a confirmation the nonce. The email a set
    /// queues is only counted: nothing here opens it.
    fn bindContact(self: *StandIn, body: []const u8) Error!void {
        var values: [16]?[]const u8 = @splat(null);
        const count = try bindValues(body, &values);
        const expected: u32 = switch (self.extended) {
            .read_contact, .read_pending, .remove_contact => 1,
            .confirm_contact => 2,
            .set_contact => 15,
            else => unreachable,
        };
        if (count != expected) return error.Malformed;
        for (values[0..count]) |value| if (value == null) return error.Malformed;
        if (values[0].?.len != 8) return error.Malformed;
        const user = std.mem.readInt(i64, values[0].?[0..8], .big);
        if (user <= 0) return error.Malformed;
        self.bound_contact = .{ .user = user };
        if (self.extended == .confirm_contact) {
            if (values[1].?.len != 24) return error.Malformed;
            @memcpy(&self.bound_contact.nonce, values[1].?);
        }
        if (self.extended == .set_contact) {
            const lengths = [_]usize{ 2, 2, 24, 16 };
            for (lengths, values[1..5]) |length, value| if (value.?.len != length) return error.Malformed;
            const ciphertext = values[5].?;
            if (ciphertext.len < 3 or ciphertext.len > contact_address_size_max) return error.Malformed;
            if (values[6].?.len != 32) return error.Malformed;
            var sealed: Users.SealedAddress = .{
                .version = std.mem.readInt(i16, values[1].?[0..2], .big),
                .key_id = std.mem.readInt(i16, values[2].?[0..2], .big),
                .len = @intCast(ciphertext.len),
            };
            @memcpy(&sealed.nonce, values[3].?);
            @memcpy(&sealed.tag, values[4].?);
            @memcpy(sealed.ciphertext[0..ciphertext.len], ciphertext);
            self.bound_contact.sealed = sealed;
            @memcpy(&self.bound_contact.hash, values[6].?);
            // The email's user is the row's.
            if (!std.mem.eql(u8, values[7].?, values[0].?)) return error.Malformed;
            const mail_lengths = [_]usize{ 4, 2, 2, 2, 24, 16 };
            for (mail_lengths, values[8..14]) |length, value| if (value.?.len != length) return error.Malformed;
            self.bound_contact.day_cap = std.mem.readInt(i32, values[8].?[0..4], .big);
            if (self.bound_contact.day_cap < 1) return error.Malformed;
            const mail = values[14].?;
            if (mail.len == 0 or mail.len > mail_message_size_max) return error.Malformed;
            const held = &self.bound_contact.mail;
            held.* = .{
                .kind = std.mem.readInt(i16, values[9].?[0..2], .big),
                .key_id = std.mem.readInt(i16, values[11].?[0..2], .big),
                .len = @intCast(mail.len),
            };
            @memcpy(&held.nonce, values[12].?);
            @memcpy(&held.tag, values[13].?);
            @memcpy(held.ciphertext[0..mail.len], mail);
        }
        assert(self.bound_contact.user == user);
    }

    /// A contact statement, against the store: refused as a syntax error without one.
    fn contact(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        const kind = self.extended;
        self.extended = .unknown;
        const bound = self.bound_contact;
        self.bound_contact = .{};
        // A Sync with no Bind of its own: Postgres would refuse the unbound portal.
        if (bound.user == 0) return error.Malformed;
        const store = self.users orelse {
            try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
            return out.ready();
        };
        try out.message('1', "");
        try out.message('2', "");
        const column = "\x00\x00\x00\x00\x00\x00\x00";
        const int2 = "\x00\x00\x00\x15\x00\x02\xff\xff\xff\xff\x00\x01";
        const int8 = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
        const bytea = "\x00\x00\x00\x11\xff\xff\xff\xff\xff\xff\x00\x01";
        const boolean = "\x00\x00\x00\x10\x00\x01\xff\xff\xff\xff\x00\x01";
        const sealed = "v" ++ column ++ int2 ++ "k" ++ column ++ int2 ++ "n" ++ column ++ bytea ++ "t" ++ column ++ bytea ++ "c" ++ column ++ bytea;
        try out.message('T', switch (kind) {
            .read_contact => "\x00\x0c" ++ sealed ++ sealed ++ "e" ++ column ++ int8 ++ "l" ++ column ++ boolean,
            .read_pending => "\x00\x03h" ++ column ++ bytea ++ "n" ++ column ++ bytea ++ "l" ++ column ++ boolean,
            .remove_contact => "\x00\x01count" ++ column ++ int8,
            else => "\x00\x01user_id" ++ column ++ int8,
        });
        const refused: ?*const [5]u8 = refused: {
            if (store.contact_refusal) |code| {
                store.contact_refusal = null;
                break :refused code;
            }
            break :refused switch (kind) {
                .read_contact => try readContact(store, bound.user, out),
                .set_contact => try setContact(store, &bound, out),
                .read_pending => try readPending(store, bound.user, out),
                .confirm_contact => try confirmContact(store, &bound, out),
                .remove_contact => try removeContact(store, bound.user, out),
                else => unreachable,
            };
        };
        if (refused) |code| {
            try out.begin('E');
            try out.string("SERROR");
            try out.bytes("C");
            try out.string(code);
            try out.bytes("Mrefused\x00\x00");
            out.finish();
        } else try out.message('C', "SELECT 1\x00");
        try out.ready();
        assert(self.extended == .unknown);
    }

    /// Bound value `at`, which must be there.
    fn boundText(self: *const StandIn, at: u32) Error![]const u8 {
        assert(at < bound_max);
        const len = self.bound_len[at] orelse return error.Malformed;
        return self.bound[at][0..len];
    }

    /// Bound value `at` as an int8 above zero.
    fn boundId(self: *const StandIn, at: u32) Error!i64 {
        assert(at < bound_max);
        const bytes = try self.boundText(at);
        if (bytes.len != 8) return error.Malformed;
        const value = std.mem.readInt(i64, bytes[0..8], .big);
        if (value <= 0) return error.Malformed;
        assert(self.bound_len[at].? == 8);
        return value;
    }

    /// A login statement, against the store: refused as a syntax error without one.
    fn login(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        const kind = self.extended;
        self.extended = .unknown;
        const store = self.users orelse {
            try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
            return out.ready();
        };
        try out.message('1', "");
        try out.message('2', "");
        const column = "\x00\x00\x00\x00\x00\x00\x00";
        const int8 = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
        const text = "\x00\x00\x00\x19\xff\xff\xff\xff\xff\xff\x00\x01";
        try out.message('T', switch (kind) {
            .find_character => "\x00\x02user_id" ++ column ++ int8 ++ "owner_hash" ++ column ++ text,
            .name_main, .choose_main, .remove_character, .set_label => "\x00\x01name" ++ column ++ text,
            .list_characters => "\x00\x04character_id" ++ column ++ int8 ++ "name" ++ column ++ text ++
                "coalesce" ++ column ++ "\x00\x00\x00\x10\x00\x01\xff\xff\xff\xff\x00\x01" ++
                "label" ++ column ++ text,
            .read_account => "\x00\x02timezone" ++ column ++ text ++ "availability" ++ column ++ text,
            .save_account, .save_leave => "\x00\x01id" ++ column ++ int8,
            .read_leave => "\x00\x03leave_start" ++ column ++ int8 ++ "leave_end" ++ column ++ int8 ++
                "leave_note" ++ column ++ text,
            .append_audit => "\x00\x01id" ++ column ++ int8,
            .list_leaves => "\x00\x06name" ++ column ++ text ++ "count" ++ column ++ int8 ++ "leave_start" ++ column ++ int8 ++
                "leave_end" ++ column ++ int8 ++ "leave_note" ++ column ++ text ++ "total" ++ column ++ int8,
            .list_availability => "\x00\x03timezone" ++ column ++ text ++ "availability" ++ column ++ text ++ "name" ++ column ++ text,
            else => "\x00\x01user_id" ++ column ++ int8,
        });
        const refused: ?*const [5]u8 = switch (kind) {
            .find_character => try self.findCharacter(store, out),
            .create_user => try self.createUser(store, out),
            .link_alt => try self.linkAlt(store, out),
            .unlink => try self.unlinkCharacter(store, out),
            .name_main => try self.nameMain(store, out),
            .list_characters => try self.listCharacters(store, out),
            .choose_main => try self.chooseMain(store, out),
            .remove_character => try self.removeCharacter(store, out),
            .set_label => try self.setLabel(store, out),
            .read_account => try self.readAccount(store, out),
            .save_account => try self.saveAccount(store, out),
            .read_leave => try self.readLeave(store, out),
            .save_leave => try self.saveLeave(store, out),
            .append_audit => try self.appendAudit(store, out),
            .list_leaves => try self.listLeaves(store, out),
            .list_availability => try self.listAvailability(store, out),
            else => unreachable,
        };
        if (refused) |code| {
            try out.begin('E');
            try out.string("SERROR");
            try out.bytes("C");
            try out.string(code);
            try out.bytes("Mrefused\x00\x00");
            out.finish();
        } else try out.message('C', "DONE\x00");
        try out.ready();
    }

    fn findCharacter(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const row = store.characterRow(try self.boundId(0)) orelse return null;
        assert(row.owner_len > 0);
        try out.begin('D');
        try out.int(i16, 2);
        try out.int(i32, 8);
        try out.int(i64, row.user);
        try out.int(i32, row.owner_len);
        try out.bytes(row.ownerSlice());
        out.finish();
        return null;
    }

    fn createUser(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const id = try self.boundId(0);
        if (store.characterRow(id) != null) return "23505";
        // Room for both rows first: the statement makes both or neither.
        if (!store.hasRoom()) return "53100";
        const owner = try self.boundText(1);
        const name = try self.boundText(2);
        const user = store.newUser(id).?;
        assert(store.link(id, user, owner, name));
        try idRow(out, user);
        return null;
    }

    fn linkAlt(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const id = try self.boundId(0);
        const owner_of = try self.boundId(1);
        assert(id > 0 and owner_of > 0);
        // The cap's trigger runs before the unique and foreign key checks, so a full user
        // is refused first; a user that doesn't exist counts no characters.
        if (store.full(owner_of)) return characters_full_sqlstate;
        if (store.characterRow(id) != null) return "23505";
        const user = store.userRow(owner_of) orelse return "23503";
        if (!store.link(id, owner_of, try self.boundText(2), try self.boundText(3))) return "53100";
        if (user.main == 0) user.main = id;
        try idRow(out, owner_of);
        return null;
    }

    fn unlinkCharacter(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const row = store.characterRow(try self.boundId(0)) orelse return null;
        const owner = try self.boundText(1);
        const owner_of = try self.boundId(2);
        assert(row.id > 0 and owner_of > 0);
        if (row.user != owner_of or !std.mem.eql(u8, row.ownerSlice(), owner)) return null;
        store.unlink(row);
        try idRow(out, owner_of);
        return null;
    }

    fn nameMain(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const user = store.userRow(try self.boundId(0)) orelse return null;
        const id = try self.boundId(1);
        if (user.main == 0) {
            const row = store.characterRow(id) orelse return "23503";
            if (row.user != user.id) return "23503";
            user.main = id;
        }
        // The main is one of the user's own characters: the two-column foreign key.
        const main = store.characterRow(user.main) orelse return null;
        assert(main.user == user.id);
        try out.begin('D');
        try out.int(i16, 1);
        try out.int(i32, main.name_len);
        try out.bytes(main.nameSlice());
        out.finish();
        return null;
    }

    /// `RemoveCharacter`: the character goes, with its token, when it is one of the user's
    /// and not their main, and its name comes back; otherwise no row and nothing changes.
    fn removeCharacter(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const owner_of = try self.boundId(0);
        const id = try self.boundId(1);
        if (store.refuse_remove) {
            store.refuse_remove = false;
            return "57014";
        }
        const user = store.userRow(owner_of) orelse return null;
        const row = store.characterRow(id) orelse return null;
        // `<>` against a NULL main is never true: a user with no main removes nothing.
        if (row.user != owner_of or user.main == 0 or user.main == id) return null;
        var name: [bound_size_max]u8 = undefined;
        const name_len = row.name_len;
        @memcpy(name[0..name_len], row.nameSlice());
        const main = user.main;
        store.unlink(row);
        // Removing an alt never moves the main.
        assert(user.main == main and store.characterRow(id) == null);
        try out.begin('D');
        try out.int(i16, 1);
        try out.int(i32, name_len);
        try out.bytes(name[0..name_len]);
        out.finish();
        return null;
    }

    /// `ChooseMain`: the character becomes the user's main when it is one of theirs, and
    /// its name comes back; otherwise no row and nothing changes.
    fn chooseMain(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const owner_of = try self.boundId(0);
        const id = try self.boundId(1);
        if (store.refuse_choose) {
            store.refuse_choose = false;
            return "57014";
        }
        const user = store.userRow(owner_of) orelse return null;
        const row = store.characterRow(id) orelse return null;
        if (row.user != owner_of) return null;
        user.main = id;
        assert(user.id == row.user);
        try out.begin('D');
        try out.int(i16, 1);
        try out.int(i32, row.name_len);
        try out.bytes(row.nameSlice());
        out.finish();
        return null;
    }

    /// `SetLabel`: the character's label becomes the bound one (NULL clears it) when it is
    /// one of the user's, and its name comes back; otherwise no row and nothing changes.
    fn setLabel(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const owner_of = try self.boundId(0);
        const id = try self.boundId(1);
        if (store.refuse_label) {
            store.refuse_label = false;
            return "57014";
        }
        const row = store.characterRow(id) orelse return null;
        if (row.user != owner_of) return null;
        if (self.bound_len[2]) |len| {
            // The column's check: a label is never empty, and its outer spaces are trimmed.
            const label = self.bound[2][0..len];
            if (len == 0 or label[0] == ' ' or label[len - 1] == ' ') return "23514";
            @memcpy(row.label[0..len], label);
        }
        row.label_len = self.bound_len[2];
        assert(row.label_len == null or row.label_len.? > 0);
        try out.begin('D');
        try out.int(i16, 1);
        try out.int(i32, row.name_len);
        try out.bytes(row.nameSlice());
        out.finish();
        return null;
    }

    /// `ReadAccount`: the user's timezone and availability, or no row for a user it
    /// doesn't hold.
    fn readAccount(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const row = store.userRow(try self.boundId(0)) orelse return null;
        assert(row.id > 0);
        try out.begin('D');
        try out.int(i16, 2);
        for ([_]?[]const u8{ row.timezoneSlice(), row.availabilitySlice() }) |field| {
            if (field) |bytes| {
                try out.int(i32, @intCast(bytes.len));
                try out.bytes(bytes);
            } else try out.int(i32, -1);
        }
        out.finish();
        return null;
    }

    /// `SaveAccount`: the user's timezone and availability become the bound ones (NULL
    /// clears either) and the user's ID comes back, or no row for a user it doesn't hold.
    /// Migration 6's checks, repeated below, refuse a value the app couldn't read back.
    fn saveAccount(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const id = try self.boundId(0);
        if (store.refuse_account) {
            store.refuse_account = false;
            return "57014";
        }
        const row = store.userRow(id) orelse return null;
        const timezone: ?[]const u8 = if (self.bound_len[1]) |len| self.bound[1][0..len] else null;
        const availability: ?[]const u8 = if (self.bound_len[2]) |len| self.bound[2][0..len] else null;
        if (!timezoneAllowed(timezone) or !availabilityAllowed(availability)) return "23514";
        if (self.bound_len[1]) |len| @memcpy(row.timezone[0..len], self.bound[1][0..len]);
        if (self.bound_len[2]) |len| @memcpy(row.availability[0..len], self.bound[2][0..len]);
        row.timezone_len = self.bound_len[1];
        row.availability_len = self.bound_len[2];
        assert(row.id == id);
        try out.begin('D');
        try out.int(i16, 1);
        try out.int(i32, 8);
        try out.int(i64, row.id);
        out.finish();
        return null;
    }

    /// `ReadLeave`: the user's leave, its times as int8 seconds, or no row for a user it
    /// doesn't hold.
    fn readLeave(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const row = store.userRow(try self.boundId(0)) orelse return null;
        assert(row.id > 0);
        try out.begin('D');
        try out.int(i16, 3);
        for ([_]?i64{ row.leave_start, row.leave_end }) |field| {
            if (field) |seconds| {
                try out.int(i32, 8);
                try out.int(i64, seconds);
            } else try out.int(i32, -1);
        }
        if (row.leaveNoteSlice()) |note| {
            try out.int(i32, @intCast(note.len));
            try out.bytes(note);
        } else try out.int(i32, -1);
        out.finish();
        return null;
    }

    /// `SaveLeave`: the user's leave becomes the bound one (all NULL clears it) and the
    /// user's ID comes back, or no row for a user it doesn't hold. Migration 7's check,
    /// repeated below, refuses a leave the app couldn't read back.
    fn saveLeave(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const id = try self.boundId(0);
        if (store.refuse_leave) {
            store.refuse_leave = false;
            return "57014";
        }
        const row = store.userRow(id) orelse return null;
        const leave_start = try self.boundSeconds(1);
        const leave_end = try self.boundSeconds(2);
        const note: ?[]const u8 = if (self.bound_len[3]) |len| self.bound[3][0..len] else null;
        if (!leaveAllowed(leave_start, leave_end, note)) return "23514";
        row.leave_start = leave_start;
        row.leave_end = leave_end;
        if (note) |bytes| @memcpy(row.leave_note[0..bytes.len], bytes);
        row.leave_note_len = self.bound_len[3];
        assert(row.id == id);
        try out.begin('D');
        try out.int(i16, 1);
        try out.int(i32, 8);
        try out.int(i64, row.id);
        out.finish();
        return null;
    }

    /// The audit log's INSERT: the entry is counted, its actor and action kept, and its
    /// ID (the count) comes back. The table's checks, repeated: an actor above zero, an
    /// action of 1 to 48 bytes of dot-separated lowercase words, a subject NULL or above
    /// zero, a detail of at most 1024 bytes with no control character.
    fn appendAudit(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const actor = try self.boundId(0);
        const action = try self.boundText(1);
        if (store.refuse_audit) {
            store.refuse_audit = false;
            return "57014";
        }
        if (!auditActionAllowed(action)) return "23514";
        const subject: i64 = if (self.bound_len[2] != null) try self.boundId(2) else 0;
        if (!auditDetailAllowed(try self.boundText(3))) return "23514";
        store.audits += 1;
        store.audit_actor = actor;
        store.audit_subject = subject;
        @memcpy(store.audit_action[0..action.len], action);
        store.audit_action_len = @intCast(action.len);
        try idRow(out, store.audits);
        return null;
    }

    /// The do-not-kick list: users with a main whose leave runs at the bound second or
    /// starts within the window, soonest back first, then by name byte for byte, then by
    /// ID, at most the list's rows, each with how many match in all.
    fn listLeaves(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const now = try self.boundId(0);
        if (store.refuse_view) {
            store.refuse_view = false;
            return "57014";
        }
        var picked: [Users.users_max]*const Users.User = undefined;
        var count: u32 = 0;
        for (&store.users) |*row| {
            if (row.id == 0 or row.main == 0) continue;
            const start = row.leave_start orelse continue;
            if (row.leave_end.? <= now or start > now + leave_list_days_ahead * 86_400) continue;
            var at = count;
            while (at > 0 and store.leaveBefore(row, picked[at - 1])) : (at -= 1) picked[at] = picked[at - 1];
            picked[at] = row;
            count += 1;
        }
        assert(count <= Users.users_max);
        for (picked[0..@min(count, leave_list_rows_max)]) |row| {
            const name = store.characterRowConst(row.main).?.nameSlice();
            try out.begin('D');
            try out.int(i16, 6);
            try out.int(i32, @intCast(name.len));
            try out.bytes(name);
            for ([_]i64{ store.countOf(row.id), row.leave_start.?, row.leave_end.? }) |value| {
                try out.int(i32, 8);
                try out.int(i64, value);
            }
            if (row.leaveNoteSlice()) |note| {
                try out.int(i32, @intCast(note.len));
                try out.bytes(note);
            } else try out.int(i32, -1);
            try out.int(i32, 8);
            try out.int(i64, count);
            out.finish();
        }
        return null;
    }

    /// The availability overview: every user with a main, by timezone (NULL last) byte for
    /// byte, then by ID: their timezone, availability and main's name.
    fn listAvailability(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        assert(self.bound_len[0] == null); // The statement binds nothing.
        if (store.refuse_view) {
            store.refuse_view = false;
            return "57014";
        }
        var picked: [Users.users_max]*const Users.User = undefined;
        var count: u32 = 0;
        for (&store.users) |*row| {
            if (row.id == 0 or row.main == 0) continue;
            var at = count;
            while (at > 0 and zoneBefore(row, picked[at - 1])) : (at -= 1) picked[at] = picked[at - 1];
            picked[at] = row;
            count += 1;
        }
        for (picked[0..count]) |row| {
            const name = store.characterRowConst(row.main).?.nameSlice();
            try out.begin('D');
            try out.int(i16, 3);
            for ([_]?[]const u8{ row.timezoneSlice(), row.availabilitySlice(), name }) |field| {
                if (field) |bytes| {
                    try out.int(i32, @intCast(bytes.len));
                    try out.bytes(bytes);
                } else try out.int(i32, -1);
            }
            out.finish();
        }
        assert(count <= Users.users_max);
        return null;
    }

    /// A bound int8 of any value, or null for NULL.
    fn boundSeconds(self: *const StandIn, at: u32) Error!?i64 {
        assert(at > 0 and at < bound_max); // Parameter 0 is the user's ID.
        const len = self.bound_len[at] orelse return null;
        if (len != 8) return error.Malformed;
        const value = std.mem.readInt(i64, self.bound[at][0..8], .big);
        assert(self.state == .ready);
        return value;
    }

    /// The user's characters, as `ListCharacters` sorts them: the main first, then grouped
    /// by label byte for byte with those with none last, then by name byte for byte, then
    /// by ID.
    fn listCharacters(self: *StandIn, store: *Users, out: *Output) Error!?*const [5]u8 {
        assert(self.state == .ready);
        const owner_of = try self.boundId(0);
        if (store.refuse_list) {
            store.refuse_list = false;
            return "57014";
        }
        // The join: a user Postgres doesn't hold has no rows.
        const main: i64 = if (store.userRowConst(owner_of)) |user| user.main else return null;
        var picked: [Users.characters_max]*const Users.Character = undefined;
        var count: u32 = 0;
        for (&store.characters) |*row| {
            if (row.id == 0 or row.user != owner_of) continue;
            // Insertion: shift every row that sorts after this one up a place.
            var at = count;
            while (at > 0 and listsBefore(row, picked[at - 1], main)) : (at -= 1) picked[at] = picked[at - 1];
            picked[at] = row;
            count += 1;
        }
        assert(count == store.countOf(owner_of));
        for (picked[0..count]) |row| {
            try out.begin('D');
            try out.int(i16, 4);
            try out.int(i32, 8);
            try out.int(i64, row.id);
            try out.int(i32, row.name_len);
            try out.bytes(row.nameSlice());
            try out.int(i32, 1);
            try out.bytes(&.{@intFromBool(row.id == main)});
            if (row.labelSlice()) |label| {
                try out.int(i32, @intCast(label.len));
                try out.bytes(label);
            } else try out.int(i32, -1);
            out.finish();
        }
        return null;
    }

    /// The bound values of a group statement, by its action's parameters: actor, then for
    /// create the permission, name, description and kind; edit the permission, group,
    /// name, description and kind; delete the permission and group; join, cancel and leave
    /// the group; ask the group and note; the rest the permission, group and person.
    fn groupBound(self: *const StandIn) Error!GroupBound {
        const action = self.group_action;
        var bound: GroupBound = .{ .action = action, .actor = try self.boundId(0) };
        switch (action) {
            .join, .cancel, .leave, .ask => {
                bound.group = try self.boundId(1);
                if (action == .ask) bound.texts[0] = try self.boundText(2);
                return bound;
            },
            else => bound.admin = try self.boundBool(1),
        }
        switch (action) {
            .create => for (&bound.texts, 2..) |*text, at| {
                text.* = try self.boundText(@intCast(at));
            },
            .edit => {
                bound.group = try self.boundId(2);
                for (&bound.texts, 3..) |*text, at| text.* = try self.boundText(@intCast(at));
            },
            .delete => bound.group = try self.boundId(2),
            else => {
                bound.group = try self.boundId(2);
                bound.subject = try self.boundId(3);
            },
        }
        assert(bound.actor > 0);
        assert(action == .create or bound.group > 0);
        return bound;
    }

    /// Bound value `at` as a binary bool.
    fn boundBool(self: *const StandIn, at: u32) Error!bool {
        assert(at < bound_max);
        const bytes = try self.boundText(at);
        if (bytes.len != 1 or bytes[0] > 1) return error.Malformed;
        assert(self.bound_len[at].? == 1);
        return bytes[0] == 1;
    }

    /// A groups admin read, against the stores, as Postgres would answer it: its rows
    /// oldest first from the bound offset, each with the count of all. Refused as a syntax
    /// error without both stores.
    fn groupRead(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        assert(self.extended == .group_read);
        self.extended = .unknown;
        const users = self.users orelse return self.syntaxError(out);
        const groups = self.groups orelse return self.syntaxError(out);
        try out.message('1', "");
        try out.message('2', "");
        const column = "\x00\x00\x00\x00\x00\x00\x00";
        const boolean = "\x00\x00\x00\x10\x00\x01\xff\xff\xff\xff\x00\x01";
        const int8 = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
        const text = "\x00\x00\x00\x19\xff\xff\xff\xff\xff\xff\x00\x01";
        try out.message('T', switch (self.group_read) {
            .groups => "\x00\x08id" ++ column ++ int8 ++ "name" ++ column ++ text ++ "kind" ++ column ++ text ++
                "members" ++ column ++ int8 ++ "waiting" ++ column ++ int8 ++ "leaders" ++ column ++ int8 ++
                "names" ++ column ++ text ++ "total" ++ column ++ int8,
            .group => "\x00\x07name" ++ column ++ text ++ "description" ++ column ++ text ++ "kind" ++ column ++ text ++
                "user_id" ++ column ++ int8 ++ "main" ++ column ++ text ++ "leader" ++ column ++ boolean ++ "total" ++ column ++ int8,
            .requests => "\x00\x07group_id" ++ column ++ int8 ++ "name" ++ column ++ text ++ "user_id" ++ column ++ int8 ++
                "main" ++ column ++ text ++ "note" ++ column ++ text ++ "asked" ++ column ++ int8 ++ "total" ++ column ++ int8,
            .person => "\x00\x01user_id" ++ column ++ int8,
            .member => "\x00\x0apart" ++ column ++ int8 ++ "at" ++ column ++ int8 ++ "group_id" ++ column ++ int8 ++
                "name" ++ column ++ text ++ "kind" ++ column ++ text ++ "leader" ++ column ++ boolean ++
                "user_id" ++ column ++ int8 ++ "main" ++ column ++ text ++ "text" ++ column ++ text ++ "total" ++ column ++ int8,
            .users => "\x00\x04id" ++ column ++ int8 ++ "main" ++ column ++ text ++ "characters" ++ column ++ int8 ++
                "total" ++ column ++ int8,
            .user => "\x00\x09part" ++ column ++ int8 ++ "at" ++ column ++ int8 ++ "id" ++ column ++ int8 ++
                "name" ++ column ++ text ++ "label" ++ column ++ text ++ "flag" ++ column ++ boolean ++
                "leave_start" ++ column ++ int8 ++ "leave_end" ++ column ++ int8 ++ "note" ++ column ++ text,
        });
        if (groups.refuse_read) {
            groups.refuse_read = false;
            try out.message('E', "SERROR\x00C57014\x00Mcanceled\x00\x00");
            return out.ready();
        }
        switch (self.group_read) {
            .groups => try self.readGroups(groups, users, out),
            .group => try self.readGroup(groups, users, out),
            .requests => try self.readRequests(groups, users, out),
            .person => try self.readPerson(users, out),
            .member => try self.readMember(groups, users, out),
            .users => try self.readUsers(users, out),
            .user => try self.readUser(groups, users, out),
        }
        try out.message('C', "SELECT\x00");
        try out.ready();
    }

    fn fieldText(out: *Output, value: ?[]const u8) Error!void {
        assert(out.length <= out.buffer.len);
        const bytes = value orelse return out.int(i32, -1);
        assert(bytes.len <= 3 * bound_size_max + 2);
        try out.int(i32, @intCast(bytes.len));
        try out.bytes(bytes);
    }

    fn fieldInt8(out: *Output, value: i64) Error!void {
        assert(out.length <= out.buffer.len);
        try out.int(i32, 8);
        try out.int(i64, value);
    }

    /// The bound offset of a read, at `at`: an int8 of zero or more.
    fn boundOffset(self: *const StandIn, at: u32) Error!u32 {
        assert(at < bound_max);
        const len = self.bound_len[at] orelse return error.Malformed;
        if (len != 8) return error.Malformed;
        const value = std.mem.readInt(i64, self.bound[at][0..8], .big);
        if (value < 0) return error.Malformed;
        return @intCast(@min(value, std.math.maxInt(u32)));
    }

    fn readGroups(self: *StandIn, groups: *Groups, users: *Users, out: *Output) Error!void {
        assert(self.group_read == .groups);
        const offset = try self.boundOffset(0);
        var picked: [Groups.rows_max]*const Groups.Group = undefined;
        var count: u32 = 0;
        for (&groups.groups) |*row| if (row.id != 0) {
            picked[count] = row;
            count += 1;
        };
        sortBy(*const Groups.Group, picked[0..count], {}, struct {
            fn before(_: void, a: *const Groups.Group, b: *const Groups.Group) bool {
                return a.id < b.id;
            }
        }.before);
        for (picked[@min(offset, count)..@min(count, offset +| 64)]) |row| {
            var tally: [3]i64 = @splat(0); // members, waiting, leaders
            var names: [Groups.members_max][]const u8 = undefined;
            var named: u32 = 0;
            for (groups.members) |member| if (member.group == row.id) {
                tally[0] += 1;
                if (member.leader) {
                    tally[2] += 1;
                    if (mainNameOf(users, member.user)) |name| {
                        names[named] = name;
                        named += 1;
                    }
                }
            };
            for (groups.requests) |request| tally[1] += @intFromBool(request.group == row.id);
            sortBy([]const u8, names[0..named], {}, struct {
                fn before(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.before);
            var joined: [3 * bound_size_max + 2]u8 = undefined;
            var joined_len: usize = 0;
            for (names[0..@min(named, 3)], 0..) |name, at| {
                if (at > 0) {
                    joined[joined_len] = '\n';
                    joined_len += 1;
                }
                @memcpy(joined[joined_len..][0..name.len], name);
                joined_len += name.len;
            }
            try out.begin('D');
            try out.int(i16, 8);
            try fieldInt8(out, row.id);
            try fieldText(out, row.nameSlice());
            try fieldText(out, @tagName(row.kind));
            for (tally) |value| try fieldInt8(out, value);
            try fieldText(out, if (named == 0) null else joined[0..joined_len]);
            try fieldInt8(out, count);
            out.finish();
        }
    }

    fn readGroup(self: *StandIn, groups: *Groups, users: *Users, out: *Output) Error!void {
        assert(self.group_read == .group);
        const id = try self.boundId(0);
        const offset = try self.boundOffset(1);
        const group = groups.groupRow(id) orelse return;
        assert(group.id == id);
        var picked: [Groups.members_max]Groups.Member = undefined;
        var count: u32 = 0;
        for (groups.members) |member| if (member.group == id) {
            picked[count] = member;
            count += 1;
        };
        sortBy(Groups.Member, picked[0..count], {}, struct {
            fn before(_: void, a: Groups.Member, b: Groups.Member) bool {
                return a.order < b.order;
            }
        }.before);
        if (count == 0 and offset == 0) {
            try out.begin('D');
            try out.int(i16, 7);
            try fieldText(out, group.nameSlice());
            try fieldText(out, group.descriptionSlice());
            try fieldText(out, @tagName(group.kind));
            for (0..3) |_| try out.int(i32, -1);
            try fieldInt8(out, 0);
            out.finish();
            return;
        }
        for (picked[@min(offset, count)..@min(count, offset +| 64)]) |member| {
            try out.begin('D');
            try out.int(i16, 7);
            try fieldText(out, group.nameSlice());
            try fieldText(out, group.descriptionSlice());
            try fieldText(out, @tagName(group.kind));
            try fieldInt8(out, member.user);
            try fieldText(out, mainNameOf(users, member.user));
            try out.int(i32, 1);
            try out.int(u8, @intFromBool(member.leader));
            try fieldInt8(out, count);
            out.finish();
        }
    }

    /// The moment the stand-in says request number `order` was made: a minute apart.
    pub const asked_epoch: i64 = 1_797_940_800;

    fn readRequests(self: *StandIn, groups: *Groups, users: *Users, out: *Output) Error!void {
        assert(self.group_read == .requests);
        const offset = try self.boundOffset(0);
        var picked: [Groups.requests_max]*const Groups.Request = undefined;
        var count: u32 = 0;
        for (&groups.requests) |*request| if (request.group != 0) {
            picked[count] = request;
            count += 1;
        };
        sortBy(*const Groups.Request, picked[0..count], {}, struct {
            fn before(_: void, a: *const Groups.Request, b: *const Groups.Request) bool {
                return a.order < b.order;
            }
        }.before);
        for (picked[@min(offset, count)..@min(count, offset +| 64)]) |request| {
            try out.begin('D');
            try out.int(i16, 7);
            try fieldInt8(out, request.group);
            try fieldText(out, groups.groupRow(request.group).?.nameSlice());
            try fieldInt8(out, request.user);
            try fieldText(out, mainNameOf(users, request.user));
            try fieldText(out, request.noteSlice());
            try fieldInt8(out, asked_epoch + @as(i64, request.order) * 60);
            try fieldInt8(out, count);
            out.finish();
        }
    }

    /// The people list: users with a character whose name starts with the bound search,
    /// ASCII case ignored (everyone for an empty one), by main's name byte for byte with
    /// no main last, then by ID, from the bound offset, each with their characters and the
    /// count of all found.
    fn readUsers(self: *StandIn, users: *Users, out: *Output) Error!void {
        assert(self.group_read == .users);
        const search = try self.boundText(0);
        const offset = try self.boundOffset(1);
        assert(search.len <= bound_size_max);
        var picked: [Users.users_max]*const Users.User = undefined;
        var count: u32 = 0;
        for (&users.users) |*row| if (row.id != 0 and userMatches(users, row.id, search)) {
            picked[count] = row;
            count += 1;
        };
        sortBy(*const Users.User, picked[0..count], @as(*const Users, users), struct {
            fn before(store: *const Users, a: *const Users.User, b: *const Users.User) bool {
                const a_name = mainNameOf(store, a.id);
                const b_name = mainNameOf(store, b.id);
                if (a_name == null or b_name == null) return a_name != null or (b_name == null and a.id < b.id);
                const order = std.mem.order(u8, a_name.?, b_name.?);
                return order == .lt or (order == .eq and a.id < b.id);
            }
        }.before);
        for (picked[@min(offset, count)..@min(count, offset +| admin_rows_max)]) |row| {
            try out.begin('D');
            try out.int(i16, 4);
            try fieldInt8(out, row.id);
            try fieldText(out, mainNameOf(users, row.id));
            try fieldInt8(out, users.countOf(row.id));
            try fieldInt8(out, count);
            out.finish();
        }
    }

    /// One person: their own row with the leave, every character (the main first, then by
    /// name byte for byte, then by ID) with its label, and every group they are in (by
    /// name, then ID) with their leader mark. No row for a person who isn't there.
    fn readUser(self: *StandIn, groups: *Groups, users: *Users, out: *Output) Error!void {
        assert(self.group_read == .user);
        const id = try self.boundId(0);
        const person = users.userRowConst(id) orelse return;
        assert(person.id == id);
        try out.begin('D');
        try out.int(i16, 9);
        try fieldInt8(out, 0);
        try fieldInt8(out, 1);
        for (0..3) |_| try out.int(i32, -1);
        try fieldBool(out, false);
        if (person.leave_start) |start| try fieldInt8(out, start) else try out.int(i32, -1);
        if (person.leave_end) |end| try fieldInt8(out, end) else try out.int(i32, -1);
        try fieldText(out, person.leaveNoteSlice());
        out.finish();
        var characters: [Users.characters_max]*const Users.Character = undefined;
        var count: u32 = 0;
        for (&users.characters) |*row| if (row.id != 0 and row.user == id) {
            characters[count] = row;
            count += 1;
        };
        sortBy(*const Users.Character, characters[0..count], person.main, struct {
            fn before(main: i64, a: *const Users.Character, b: *const Users.Character) bool {
                if ((a.id == main) != (b.id == main)) return a.id == main;
                const order = std.mem.order(u8, a.nameSlice(), b.nameSlice());
                return order == .lt or (order == .eq and a.id < b.id);
            }
        }.before);
        for (characters[0..count], 1..) |row, at| {
            try partStart(out, 1, @intCast(at), row.id);
            try fieldText(out, row.nameSlice());
            try fieldText(out, row.labelSlice());
            try fieldBool(out, row.id == person.main);
            for (0..3) |_| try out.int(i32, -1);
            out.finish();
        }
        var joined: [Groups.members_max]MemberRow = undefined;
        var places: u32 = 0;
        for (groups.members) |member| if (member.group != 0 and member.user == id) {
            joined[places] = .{ .group = groups.groupRow(member.group).?, .leader = member.leader };
            places += 1;
        };
        sortBy(MemberRow, joined[0..places], {}, byName);
        for (joined[0..places], 1..) |row, at| {
            try partStart(out, 2, @intCast(at), row.group.id);
            try fieldText(out, row.group.nameSlice());
            try out.int(i32, -1);
            try fieldBool(out, row.leader);
            for (0..3) |_| try out.int(i32, -1);
            out.finish();
        }
    }

    /// Starts a `ReadUser` row: its part, its number in the part and its ID.
    fn partStart(out: *Output, part: i64, at: i64, id: i64) Error!void {
        assert(part > 0 and at > 0);
        assert(id > 0);
        try out.begin('D');
        try out.int(i16, 9);
        try fieldInt8(out, part);
        try fieldInt8(out, at);
        try fieldInt8(out, id);
    }

    fn fieldBool(out: *Output, value: bool) Error!void {
        assert(out.length <= out.buffer.len);
        const before = out.length;
        try out.int(i32, 1);
        try out.int(u8, @intFromBool(value));
        assert(out.length == before + 5);
    }

    /// One row of the pilot's groups page read: its part, its number, and its columns.
    const MemberRow = struct {
        group: *const Groups.Group,
        leader: bool = false,
        asker: ?i64 = null,
        note: ?[]const u8 = null,
    };

    fn byName(_: void, a: MemberRow, b: MemberRow) bool {
        assert(a.group.id > 0 and b.group.id > 0);
        assert(a.group.name_len > 0 and b.group.name_len > 0);
        const order = std.mem.order(u8, a.group.nameSlice(), b.group.nameSlice());
        return order == .lt or (order == .eq and a.group.id < b.group.id);
    }

    /// The pilot's groups page read: the requests waiting on groups the pilot ($1) leads,
    /// oldest first; their groups and their requests, by name; and the groups they may join
    /// or ask to join, by name, from the bound offset ($2).
    fn readMember(self: *StandIn, groups: *Groups, users: *Users, out: *Output) Error!void {
        assert(self.group_read == .member);
        const me = try self.boundId(0);
        const offset = try self.boundOffset(1);
        var rows: [4][Groups.members_max + Groups.requests_max]MemberRow = undefined;
        var counts: [4]u32 = @splat(0);
        var orders: [Groups.requests_max]u32 = undefined;
        for (&groups.requests) |*request| if (request.group != 0) {
            // Postgres deletes a group's requests with it.
            const group = groups.groupRow(request.group) orelse continue;
            const leads = if (groups.memberRow(request.group, me)) |member| member.leader else false;
            if (request.user == me) {
                rows[2][counts[2]] = .{ .group = group };
                counts[2] += 1;
            }
            if (!leads or group.kind == .hidden) continue;
            rows[0][counts[0]] = .{ .group = group, .asker = request.user, .note = request.noteSlice() };
            orders[counts[0]] = request.order;
            counts[0] += 1;
        };
        // Oldest first: a request's `order` is when it was made.
        for (1..@max(counts[0], 1)) |start| {
            var at = start;
            while (at > 0 and orders[at] < orders[at - 1]) : (at -= 1) {
                std.mem.swap(MemberRow, &rows[0][at], &rows[0][at - 1]);
                std.mem.swap(u32, &orders[at], &orders[at - 1]);
            }
        }
        for (groups.members) |member| if (member.group != 0 and member.user == me) {
            rows[1][counts[1]] = .{ .group = groups.groupRow(member.group) orelse continue, .leader = member.leader };
            counts[1] += 1;
        };
        for (&groups.groups) |*group| if (group.id != 0 and group.kind != .hidden and
            groups.memberRow(group.id, me) == null and groups.requestRow(group.id, me) == null)
        {
            rows[3][counts[3]] = .{ .group = group, .note = group.descriptionSlice() };
            counts[3] += 1;
        };
        assert(counts[1] + counts[2] <= Groups.members_max + Groups.requests_max);
        for (1..4) |part| sortBy(MemberRow, rows[part][0..counts[part]], {}, byName);
        for (0..4) |part| {
            const first: u32 = if (part == 3) @min(offset, counts[3]) else 0;
            const limit: u32 = if (part == 1 or part == 2) group_places_per_user_max else groups_page_rows_max;
            const last: u32 = @min(counts[part], first +| limit);
            for (rows[part][first..last], first..) |row, at| {
                try out.begin('D');
                try out.int(i16, 10);
                try fieldInt8(out, @intCast(part));
                try fieldInt8(out, @intCast(at + 1));
                try fieldInt8(out, row.group.id);
                try fieldText(out, row.group.nameSlice());
                try fieldText(out, @tagName(row.group.kind));
                try out.int(i32, 1);
                try out.int(u8, @intFromBool(row.leader));
                if (row.asker) |user| try fieldInt8(out, user) else try out.int(i32, -1);
                try fieldText(out, if (row.asker) |user| mainNameOf(users, user) else null);
                try fieldText(out, row.note);
                try fieldInt8(out, counts[part]);
                out.finish();
            }
        }
    }

    fn readPerson(self: *StandIn, users: *Users, out: *Output) Error!void {
        assert(self.group_read == .person);
        const name = try self.boundText(0);
        if (name.len == 0) return error.Malformed;
        var found: [2]i64 = undefined;
        var count: u32 = 0;
        for (&users.characters) |*row| {
            if (row.id == 0 or !std.mem.eql(u8, row.nameSlice(), name)) continue;
            if (count > 0 and found[0] == row.user) continue;
            if (count == 2) break;
            found[count] = row.user;
            count += 1;
        }
        if (count == 2 and found[1] < found[0]) std.mem.swap(i64, &found[0], &found[1]);
        assert(count < 2 or found[0] != found[1]);
        for (found[0..count]) |user| {
            try out.begin('D');
            try out.int(i16, 1);
            try fieldInt8(out, user);
            out.finish();
        }
    }

    /// A group statement, against the stores: its one row of found, allowed and changed,
    /// or the SQLSTATE that refused it. Refused as a syntax error without both stores.
    fn groupChange(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        assert(self.extended == .group_change);
        self.extended = .unknown;
        const users = self.users orelse return self.syntaxError(out);
        const groups = self.groups orelse return self.syntaxError(out);
        const bound = try self.groupBound();
        try out.message('1', "");
        try out.message('2', "");
        const column = "\x00\x00\x00\x00\x00\x00\x00";
        const boolean = "\x00\x00\x00\x10\x00\x01\xff\xff\xff\xff\x00\x01";
        const int8 = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
        try out.message('T', "\x00\x03found" ++ column ++ boolean ++ "allowed" ++ column ++ boolean ++ "changed" ++ column ++ int8);
        switch (applyGroup(groups, users, &bound)) {
            .row => |row| {
                try out.begin('D');
                try out.int(i16, 3);
                try out.int(i32, 1);
                try out.int(u8, @intFromBool(row.found));
                try out.int(i32, 1);
                try out.int(u8, @intFromBool(row.allowed));
                try out.int(i32, 8);
                try out.int(i64, row.changed);
                out.finish();
                try out.message('C', "SELECT 1\x00");
            },
            .refused => |code| {
                try out.begin('E');
                try out.string("SERROR");
                try out.bytes("C");
                try out.string(code);
                try out.bytes("Mrefused\x00\x00");
                out.finish();
            },
        }
        try out.ready();
    }

    fn syntaxError(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        assert(self.extended == .unknown);
        try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
        try out.ready();
    }

    fn fatal(self: *StandIn, out: *Output, code: *const [5]u8, text: []const u8) Error!void {
        assert(self.state != .closed);
        assert(text.len > 0);
        try out.begin('E');
        try out.string("SFATAL");
        try out.bytes("C");
        try out.string(code);
        try out.bytes("M");
        try out.string(text);
        try out.bytes(&.{0});
        out.finish();
        self.state = .closed;
    }
};

/// The audit log's action check (src/storage/audit.zig), repeated since the stand-in can't
/// import the app: 1 to 48 bytes matching '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*$'.
fn auditActionAllowed(action: []const u8) bool {
    if (action.len == 0 or action.len > 48) return false;
    var word_start = true;
    for (action) |byte| {
        const letter = byte >= 'a' and byte <= 'z';
        if (word_start) {
            if (!letter) return false;
            word_start = false;
        } else if (byte == '.') {
            word_start = true;
        } else if (!letter and !std.ascii.isDigit(byte) and byte != '_') return false;
    }
    assert(action[0] >= 'a' and action[0] <= 'z');
    return !word_start;
}

/// The audit log's detail check, repeated: at most 1024 bytes and no character
/// '[[:cntrl:]]' matches (C0, DEL, and the C1 code points as UTF-8).
fn auditDetailAllowed(detail: []const u8) bool {
    if (detail.len > 1024) return false;
    if (!std.unicode.utf8ValidateSlice(detail)) return false;
    for (detail, 0..) |byte, index| {
        if (byte < 0x20 or byte == 0x7f) return false;
        if (byte == 0xc2 and detail[index + 1] <= 0x9f) return false;
    }
    assert(detail.len <= 1024);
    return true;
}

/// Whether user `a` comes before `b` in `ListAvailability`'s order: by timezone byte for
/// byte with NULL last, then by ID.
fn zoneBefore(a: *const Users.User, b: *const Users.User) bool {
    assert(a.id > 0 and b.id > 0);
    assert(a.id != b.id);
    const a_zone = a.timezoneSlice() orelse return b.timezoneSlice() == null and a.id < b.id;
    const b_zone = b.timezoneSlice() orelse return true;
    return switch (std.mem.order(u8, a_zone, b_zone)) {
        .lt => true,
        .gt => false,
        .eq => a.id < b.id,
    };
}

/// Whether `a` comes before `b` in `ListCharacters`'s order, for a user whose main is `main`.
/// Migration 6's timezone check (users/account.zig), which the stand-in repeats since it
/// can't import the app: NULL, or 1 to 64 bytes of letters, digits, '/', '_', '+' and '-'.
fn timezoneAllowed(value: ?[]const u8) bool {
    const name = value orelse return true;
    if (name.len == 0 or name.len > 64) return false;
    for (name) |byte| {
        const allowed = std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '_' or byte == '+' or byte == '-';
        if (!allowed) return false;
    }
    assert(name.len <= 64);
    assert(name[0] != ' ');
    return true;
}

/// "HHMM" with HH 00 to 23 and MM 00 to 59, as migration 6 spells a time; its minute.
fn standInTime(text: []const u8) ?u16 {
    assert(text.len == 4);
    for (text) |digit| if (!std.ascii.isDigit(digit)) return null;
    const hours: u16 = (text[0] - '0') * 10 + (text[1] - '0');
    const minutes: u16 = (text[2] - '0') * 10 + (text[3] - '0');
    if (hours > 23 or minutes > 59) return null;
    assert(hours * 60 + minutes < 24 * 60);
    return hours * 60 + minutes;
}

/// One window, "HHMM-HHMM" with different times, or "-" where a day may be off.
fn standInItem(text: []const u8, off_allowed: bool) bool {
    if (off_allowed and std.mem.eql(u8, text, "-")) return true;
    if (text.len != 9 or text[4] != '-') return false;
    const start = standInTime(text[0..4]) orelse return false;
    const end = standInTime(text[5..9]) orelse return false;
    assert(start < 24 * 60 and end < 24 * 60);
    assert(text.len == 9);
    return start != end;
}

/// Migration 6's availability check: NULL, "d " and a window, or "w " and seven items.
fn availabilityAllowed(value: ?[]const u8) bool {
    const text = value orelse return true;
    if (text.len < 2 or text.len > 71) return false;
    if (std.mem.eql(u8, text[0..2], "d ")) return standInItem(text[2..], false);
    if (!std.mem.eql(u8, text[0..2], "w ")) return false;
    var parts = std.mem.splitScalar(u8, text[2..], ',');
    var count: u32 = 0;
    while (parts.next()) |part| : (count += 1) {
        if (count == 7 or !standInItem(part, true)) return false;
    }
    assert(count <= 7);
    assert(text.len <= 71);
    return count == 7;
}

/// Migration 7's check (users/leave.zig), which the stand-in repeats since it can't import
/// the app: all NULL, or a start from 1970 and an end up to `leave_time_max`, at most
/// `leave_seconds_max` after it, with no note or one of 1 to `leave_note_size_max` bytes
/// (valid UTF-8, as Postgres holds text) and no outer spaces.
fn leaveAllowed(leave_start: ?i64, leave_end: ?i64, note: ?[]const u8) bool {
    const first = leave_start orelse return leave_end == null and note == null;
    const last = leave_end orelse return false;
    if (first < 0 or last > leave_time_max) return false;
    if (last <= first or last - first > leave_seconds_max) return false;
    assert(first >= 0 and last <= leave_time_max);
    const text = note orelse return true;
    if (text.len == 0 or text.len > leave_note_size_max) return false;
    if (text[0] == ' ' or text[text.len - 1] == ' ') return false;
    return std.unicode.utf8ValidateSlice(text);
}

fn listsBefore(a: *const Users.Character, b: *const Users.Character, main: i64) bool {
    assert(a.id > 0 and b.id > 0);
    assert(a.id != b.id);
    if ((a.id == main) != (b.id == main)) return a.id == main;
    if (a.id != main) {
        const a_label = a.labelSlice();
        const b_label = b.labelSlice();
        if ((a_label == null) != (b_label == null)) return b_label == null;
        if (a_label != null) switch (std.mem.order(u8, a_label.?, b_label.?)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        };
    }
    return switch (std.mem.order(u8, a.nameSlice(), b.nameSlice())) {
        .lt => true,
        .gt => false,
        .eq => a.id < b.id,
    };
}

/// A row of one int8.
fn idRow(out: *Output, id: i64) Error!void {
    assert(id > 0);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, 8);
    try out.int(i64, id);
    out.finish();
}

/// The size of the whole message at the front of `input`, or null while part of it is
/// still to come. A startup message has no type byte.
fn messageSize(input: []const u8, startup: bool) Error!?u32 {
    const header: u32 = if (startup) 4 else 5;
    assert(header == 4 or header == 5);
    if (input.len < header) return null;
    const length = std.mem.readInt(i32, input[header - 4 ..][0..4], .big);
    if (length < 4 or length > message_size_max) return error.Malformed;
    const size: u32 = @as(u32, @intCast(length)) + header - 4;
    if (input.len < size) return null;
    assert(size >= 4);
    return size;
}

const Reader = struct {
    body: []const u8,
    position: u32 = 0,

    fn string(self: *Reader) Error![]const u8 {
        assert(self.position <= self.body.len);
        const end = std.mem.findScalarPos(u8, self.body, self.position, 0) orelse return error.Malformed;
        const value = self.body[self.position..end];
        self.position = @intCast(end + 1);
        assert(self.position <= self.body.len);
        return value;
    }

    fn int32(self: *Reader) Error!u32 {
        const bytes = try self.take(4);
        const value = std.mem.readInt(i32, bytes[0..4], .big);
        if (value < 0) return error.Malformed;
        assert(self.position <= self.body.len);
        return @intCast(value);
    }

    fn take(self: *Reader, count: u32) Error![]const u8 {
        assert(self.position <= self.body.len);
        if (self.body.len - self.position < count) return error.Malformed;
        const value = self.body[self.position..][0..count];
        self.position += count;
        assert(self.position <= self.body.len);
        return value;
    }
};

// ---- The child process -------------------------------------------------------------------

/// The child's connections at once. Reason: the server's pool opens at most 16.
pub const process_connections_max: u32 = 24;
/// Bytes one connection holds unanswered, and writes in one answer. Reason: the largest
/// message taken; answers are a few hundred bytes.
const process_input_max: u32 = message_size_max;
const process_output_max: u32 = 16 * 1024;
/// Polls the child makes before it gives up on its parent. Reason: one each 100 ms is
/// more than a day.
const process_polls_max: u32 = 1_000_000;
const process_poll_ms: i32 = 100;
/// The status of a child that failed rather than stopping when told.
const process_failed: u8 = 255;

/// A stand-in Postgres in a child process: its pid, its port on 127.0.0.1, and the pipe
/// whose closing tells it to exit.
pub const Process = struct {
    pid: linux.pid_t,
    port: u16,
    quit: linux.fd_t,

    /// Listens on a free port of 127.0.0.1 and forks the child that answers there, its
    /// schema starting at `schema`.
    pub fn start(options: Options, schema: u32) error{SetupFailed}!Process {
        assert(options.password.len > 0);
        assert(schema < process_failed);
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return error.SetupFailed;
        const listener: linux.fd_t = @intCast(rc);
        defer _ = linux.close(listener);
        var address: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        var size: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.bind(listener, @ptrCast(&address), size)) != .SUCCESS) return error.SetupFailed;
        if (linux.errno(linux.listen(listener, 64)) != .SUCCESS) return error.SetupFailed;
        if (linux.errno(linux.getsockname(listener, @ptrCast(&address), &size)) != .SUCCESS) return error.SetupFailed;
        var quit: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&quit, .{ .CLOEXEC = true })) != .SUCCESS) return error.SetupFailed;
        const pid_rc = linux.fork();
        if (linux.errno(pid_rc) != .SUCCESS) {
            _ = linux.close(quit[0]);
            _ = linux.close(quit[1]);
            return error.SetupFailed;
        }
        if (pid_rc == 0) {
            _ = linux.close(quit[1]);
            serveProcess(listener, quit[0], options, schema);
        }
        _ = linux.close(quit[0]);
        const process: Process = .{ .pid = @intCast(pid_rc), .port = std.mem.bigToNative(u16, address.port), .quit = quit[1] };
        assert(process.pid > 0 and process.port > 0);
        return process;
    }

    /// Tells the child to exit, waits for it, and returns its schema's version; null when
    /// it failed instead. Every other holder of the pipe's write end (a forked server not
    /// yet gone) must have exited first, or the child never sees the pipe close.
    pub fn stop(self: Process) ?u32 {
        assert(self.pid > 0);
        assert(self.quit >= 0);
        _ = linux.close(self.quit);
        var raw: i32 = 0;
        var calls: u32 = 0;
        while (calls < 64) : (calls += 1) {
            const rc = linux.waitpid(self.pid, &raw, 0);
            if (linux.errno(rc) == .INTR) continue;
            if (linux.errno(rc) != .SUCCESS) return null;
            const word: u32 = @bitCast(raw);
            if (!linux.W.IFEXITED(word)) return null;
            const status = linux.W.EXITSTATUS(word);
            return if (status == process_failed) null else status;
        }
        return null;
    }
};

/// One connection to the child: its socket, its stand-in, and bytes not yet whole
/// messages.
const ProcessConn = struct {
    fd: linux.fd_t = -1,
    server: StandIn = undefined,
    input: [process_input_max]u8 = undefined,
    input_len: u32 = 0,
};

/// The child's loop: accepts connections and answers each until the quit pipe closes,
/// then exits with its schema's version.
fn serveProcess(listener: linux.fd_t, quit: linux.fd_t, options: Options, schema_start: u32) noreturn {
    assert(listener >= 0 and quit >= 0);
    const static = struct {
        var conns: [process_connections_max]ProcessConn = @splat(.{});
        var schema: u32 = 0;
        var users: Users = .{};
        var salted: [key_size]u8 = undefined;
    };
    static.schema = schema_start;
    // Worked out once: the child answers every connection's login in turn, and a pool that
    // opens all its connections at startup would otherwise wait for one PBKDF2 each.
    saltedPassword(&options, &static.salted);
    var served = options;
    served.salted = &static.salted;
    var polls: u32 = 0;
    while (polls < process_polls_max) : (polls += 1) {
        var fds: [2 + process_connections_max]linux.pollfd = undefined;
        fds[0] = .{ .fd = quit, .events = linux.POLL.IN, .revents = 0 };
        fds[1] = .{ .fd = listener, .events = linux.POLL.IN, .revents = 0 };
        for (&static.conns, fds[2..]) |*conn, *fd| fd.* = .{ .fd = conn.fd, .events = linux.POLL.IN, .revents = 0 };
        const polled = linux.poll(&fds, fds.len, process_poll_ms);
        if (linux.errno(polled) == .INTR) continue;
        if (linux.errno(polled) != .SUCCESS) linux.exit_group(process_failed);
        if (fds[0].revents != 0) linux.exit_group(@intCast(@min(static.schema, process_failed - 1)));
        if (fds[1].revents != 0) acceptProcess(listener, &static.conns, served, &static.schema, &static.users);
        for (&static.conns, fds[2..]) |*conn, fd| {
            if (conn.fd >= 0 and fd.revents != 0) serveConn(conn);
        }
    }
    linux.exit_group(process_failed);
}

fn acceptProcess(
    listener: linux.fd_t,
    conns: *[process_connections_max]ProcessConn,
    options: Options,
    schema: *u32,
    users: *Users,
) void {
    assert(listener >= 0);
    assert(options.password.len > 0);
    const rc = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: linux.fd_t = @intCast(rc);
    for (conns) |*conn| {
        if (conn.fd >= 0) continue;
        conn.* = .{ .fd = fd };
        conn.server = .init(options, schema);
        conn.server.users = users;
        return;
    }
    _ = linux.close(fd); // Full: refused, as Postgres past max_connections.
}

/// Reads what the connection sent, answers every whole message, and closes it at end of
/// stream, on an error, or once the stand-in has closed it.
fn serveConn(conn: *ProcessConn) void {
    assert(conn.fd >= 0);
    assert(conn.input_len < conn.input.len);
    const rc = linux.read(conn.fd, conn.input[conn.input_len..].ptr, conn.input.len - conn.input_len);
    if (linux.errno(rc) == .INTR) return;
    if (linux.errno(rc) != .SUCCESS or rc == 0) return closeConn(conn);
    conn.input_len += @intCast(rc);
    var out: [process_output_max]u8 = undefined;
    var output: Output = .{ .buffer = &out };
    const taken = conn.server.feed(conn.input[0..conn.input_len], &output) catch return closeConn(conn);
    if (!writeWhole(conn.fd, out[0..output.length])) return closeConn(conn);
    @memmove(conn.input[0 .. conn.input_len - taken], conn.input[taken..conn.input_len]);
    conn.input_len -= taken;
    if (conn.server.state == .closed or conn.input_len == conn.input.len) closeConn(conn);
}

fn writeWhole(fd: linux.fd_t, bytes: []const u8) bool {
    assert(fd >= 0);
    var written: u32 = 0;
    var calls: u32 = 0;
    while (written < bytes.len and calls < 64) : (calls += 1) {
        const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        switch (linux.errno(rc)) {
            .SUCCESS => written += @intCast(rc),
            .INTR => {},
            else => return false,
        }
    }
    assert(written <= bytes.len);
    return written == bytes.len;
}

fn closeConn(conn: *ProcessConn) void {
    assert(conn.fd >= 0);
    _ = linux.close(conn.fd);
    conn.* = .{};
    assert(conn.fd == -1);
}

test "stand-in: a salted password worked out once signs exactly as one worked out per login" {
    var schema: u32 = 0;
    const options: Options = .{ .user = "app", .database = "coalition", .password = "madeUpPostgresPassword0123456789" };
    var salted: [key_size]u8 = undefined;
    saltedPassword(&options, &salted);
    var shared = options;
    shared.salted = &salted;
    const each: StandIn = .init(options, &schema);
    const once: StandIn = .init(shared, &schema);
    const message = "n=app,r=client,r=clientserver,s=c2FsdA==,i=4096,c=biws,r=clientserver";
    try std.testing.expectEqualDeep(each.signatures(message), once.signatures(message));
    // A different salted value signs differently, so the shared one is the one used.
    salted[0] ^= 1;
    try std.testing.expect(!std.mem.eql(u8, &each.signatures(message).proof, &once.signatures(message).proof));
}
