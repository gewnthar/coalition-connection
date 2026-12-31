//! A pilot's contact email (roadmap core 66, storage): one address to reach them outside
//! the game, confirmed by a one-time link before it is used.
//!
//! Job:
//!   Own migration 10. `contact_addresses` holds one row per person: the confirmed address
//!   and a pending one, each sealed like a token (src/tokens/seal.zig) and bound to the
//!   user, so neither is ever in Postgres in the clear and neither opens for anyone else;
//!   the SHA-256 of the pending address's one-time token and when it ends (24 hours); and
//!   how many confirmation emails the person was sent today (at most 3).
//!
//!   A new address stays pending until it is confirmed, and the confirmed one, if any, is
//!   kept until then. Storing the pending address and queueing its confirmation email are
//!   one statement (`SetPending`, with src/mail/queue.zig's insert as one of its CTEs), so
//!   neither happens without the other. Confirming is two statements: `ReadPending` reads
//!   the token's hash, which the caller compares in constant time, then `Confirm` moves the
//!   pending address into place, guarded by that hash so a newer request in between changes
//!   nothing, while the re-encrypt sweep giving the address a new nonce doesn't stop it. Removing clears both addresses and the token, and drops
//!   any confirmation email still queued. Confirming and removing write their audit entry
//!   in the same statement, without the address.
//!
//! Inputs:
//!   An address a pilot typed (`parseAddress`); rows read back, which are untrusted: every
//!   check is a named error. No error and no log line carries an address or a token.
//!
//! Outputs:
//!   Each statement's parameters, and a job (`Job`) that runs one of them for one user.
//!
//! Limits: `address_size_max`, `local_size_max`, `confirmations_daily_max`,
//! `token_hours`.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const seal = @import("../tokens/seal.zig");
const store = @import("../tokens/store.zig");
const mail_queue = @import("../mail/queue.zig");
const message = @import("../mail/message.zig");
const Keys = @import("../tokens/keys.zig").Keys;
const tz = @import("../tz/root.zig");
const choices = @import("contact_choices.zig");
const Topic = @import("../mail/unsubscribe.zig").Topic;

/// Bytes of an address: RFC 5321's longest path less its angle brackets.
pub const address_size_max: u32 = 254;
pub const address_size_min: u32 = 3;
/// Bytes before the @: RFC 5321's local part.
pub const local_size_max: u32 = 64;
/// Confirmation emails one person may be sent a UTC day.
pub const confirmations_daily_max: u32 = 3;
/// How long a confirmation link works.
pub const token_hours: u32 = 24;
/// Bytes of a one-time token, drawn at random; and of its SHA-256.
pub const token_length: u32 = 32;
pub const hash_length: u32 = std.crypto.hash.sha2.Sha256.digest_length;
/// The token as a link carries it: base64url, no padding.
pub const token_text_length: u32 = std.base64.url_safe_no_pad.Encoder.calcSize(token_length);

/// The SQLSTATE `contact_admit` raises when the person was sent today's confirmation emails.
pub const confirmations_sqlstate = "UE001";

comptime {
    assert(address_size_max <= message.recipient_size_max);
    assert(address_size_max <= seal.token_size_max);
    assert(token_text_length == 43);
    assert(hash_length == 32);
    assert(confirmations_daily_max < constants.mail_per_user_daily_max);
}

pub const Error = error{
    /// An address that isn't 3 to 254 bytes of printable ASCII with one @, at most 64 bytes
    /// before it and a dotted domain after it.
    AddressInvalid,
};

/// An address in a fixed buffer.
pub const Address = struct {
    bytes: [address_size_max]u8 = undefined,
    len: u16 = 0,

    pub fn slice(address: *const Address) []const u8 {
        assert(address.len <= address_size_max);
        return address.bytes[0..address.len];
    }

    pub fn wipe(address: *Address) void {
        std.crypto.secureZero(u8, &address.bytes);
        address.len = 0;
        assert(address.slice().len == 0);
    }
};

/// Checks `text` as an address: plain printable ASCII, no space, none of the characters a
/// mail header quotes, one @ with 1 to 64 bytes before it, and a domain after it with a
/// dot, no empty label, and no dot at either end. Case is kept as typed.
pub fn parseAddress(text: []const u8) Error!Address {
    if (text.len < address_size_min or text.len > address_size_max) return error.AddressInvalid;
    const at = std.mem.findScalar(u8, text, '@') orelse return error.AddressInvalid;
    if (at == 0 or at > local_size_max) return error.AddressInvalid;
    const domain = text[at + 1 ..];
    if (std.mem.findScalar(u8, domain, '@') != null) return error.AddressInvalid;
    for (text) |byte| if (!addressByte(byte)) return error.AddressInvalid;
    if (domain.len < 3 or std.mem.findScalar(u8, domain, '.') == null) return error.AddressInvalid;
    if (domain[0] == '.' or domain[domain.len - 1] == '.') return error.AddressInvalid;
    if (std.mem.find(u8, domain, "..") != null) return error.AddressInvalid;
    var address: Address = .{ .len = @intCast(text.len) };
    @memcpy(address.bytes[0..text.len], text);
    // Every address taken is one the mail queue takes as a recipient.
    const probe: message.Message = .{ .recipient = address.slice(), .subject = "-", .text = "-" };
    probe.check() catch return error.AddressInvalid;
    assert(address.len >= address_size_min);
    return address;
}

fn addressByte(byte: u8) bool {
    if (byte <= ' ' or byte >= 0x7f) return false;
    return switch (byte) {
        '"', '\\', '<', '>', ',', ';', '(', ')', '[', ']', ':' => false,
        else => true,
    };
}

/// A one-time token as a link carries it.
pub const TokenText = [token_text_length]u8;

/// Writes `token` as a link carries it.
pub fn encodeToken(token: *const [token_length]u8) TokenText {
    var text: TokenText = undefined;
    const written = std.base64.url_safe_no_pad.Encoder.encode(&text, token);
    assert(written.len == token_text_length);
    assert(std.mem.findScalar(u8, &text, '=') == null);
    return text;
}

/// Reads a token from a link: exactly its length, in base64url's alphabet, and in the one
/// form `encodeToken` writes (the last character's spare bits zero). Null for anything else.
pub fn decodeToken(text: []const u8) ?[token_length]u8 {
    if (text.len != token_text_length) return null;
    var token: [token_length]u8 = undefined;
    std.base64.url_safe_no_pad.Decoder.decode(&token, text) catch return null;
    const again = encodeToken(&token);
    if (!std.mem.eql(u8, &again, text)) return null;
    assert(token.len == token_length);
    return token;
}

/// The SHA-256 Postgres keeps of a token.
pub fn hashToken(token: *const [token_length]u8) [hash_length]u8 {
    var hash: [hash_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &hash, .{});
    assert(hash.len == hash_length);
    return hash;
}

/// Whether `token` is the one whose hash Postgres kept, compared in constant time.
pub fn tokenMatches(token: *const [token_length]u8, kept: *const [hash_length]u8) bool {
    const hash = hashToken(token);
    assert(kept.len == hash.len);
    return std.crypto.timing_safe.eql([hash_length]u8, hash, kept.*);
}

/// Today, as the confirmation count counts days: the UTC date.
const today = "(now() AT TIME ZONE 'UTC')::date";

/// The columns of one sealed address, with `prefix` before each name.
fn sealedColumns(comptime prefix: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "{s}_version int2 CHECK ({s}_version = {d}),\n" ++
            "    {s}_key_id int2 CHECK ({s}_key_id BETWEEN 0 AND 255),\n" ++
            "    {s}_nonce bytea CHECK (octet_length({s}_nonce) = {d}),\n" ++
            "    {s}_tag bytea CHECK (octet_length({s}_tag) = {d}),\n" ++
            "    {s}_ciphertext bytea CHECK (octet_length({s}_ciphertext) BETWEEN {d} AND {d}),\n" ++
            "    CHECK (({s}_version IS NULL) = ({s}_key_id IS NULL) AND ({s}_key_id IS NULL) = ({s}_nonce IS NULL)\n" ++
            "        AND ({s}_nonce IS NULL) = ({s}_tag IS NULL) AND ({s}_tag IS NULL) = ({s}_ciphertext IS NULL))",
        .{
            // Each line's placeholders, in order.
            prefix, prefix,            seal.version,
            prefix, prefix,            prefix,
            prefix, seal.nonce_length, prefix,
            prefix, seal.tag_length,   prefix,
            prefix, address_size_min,  address_size_max,
            prefix, prefix,            prefix,
            prefix, prefix,            prefix,
            prefix, prefix,
        },
    );
}

/// Migration 10: one row per person who ever asked for an address, and the function that
/// holds the daily confirmation emails. A pending address goes with its token's hash and
/// end; the row stays when the addresses are removed, so the day's count stays too.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE contact_addresses (
    \\    user_id int8 PRIMARY KEY REFERENCES users (id) ON DELETE CASCADE,
    \\    {s},
    \\    {s},
    \\    pending_token_hash bytea CHECK (octet_length(pending_token_hash) = {d}),
    \\    pending_ends_at timestamptz,
    \\    CHECK ((pending_version IS NULL) = (pending_token_hash IS NULL)
    \\        AND (pending_token_hash IS NULL) = (pending_ends_at IS NULL)),
    \\    confirmations_day date NOT NULL,
    \\    confirmations int2 NOT NULL CHECK (confirmations BETWEEN 0 AND {d})
    \\);
    \\CREATE INDEX contact_addresses_confirmed_key ON contact_addresses (confirmed_key_id);
    \\CREATE INDEX contact_addresses_pending_key ON contact_addresses (pending_key_id);
    \\CREATE FUNCTION contact_admit(who int8) RETURNS int8 LANGUAGE plpgsql AS $admit$
    \\DECLARE
    \\    asked int4;
    \\BEGIN
    \\    IF who IS NULL OR who <= 0 THEN
    \\        RAISE EXCEPTION 'contact_admit needs a user' USING ERRCODE = '22023';
    \\    END IF;
    \\    SELECT CASE WHEN confirmations_day = {s} THEN confirmations ELSE 0 END INTO asked
    \\        FROM contact_addresses WHERE user_id = who FOR UPDATE;
    \\    IF coalesce(asked, 0) >= {d} THEN
    \\        RAISE EXCEPTION 'user % was sent {d} confirmation emails today', who USING ERRCODE = '{s}';
    \\    END IF;
    \\    RETURN who;
    \\END
    \\$admit$
, .{
    sealedColumns("confirmed"), sealedColumns("pending"), hash_length,             confirmations_daily_max,
    today,                      confirmations_daily_max,  confirmations_daily_max, confirmations_sqlstate,
});

const confirmed_fields = "confirmed_version, confirmed_key_id, confirmed_nonce, confirmed_tag, confirmed_ciphertext";
const pending_fields = "pending_version, pending_key_id, pending_nonce, pending_tag, pending_ciphertext";
const sealed_types = [_]query.Type{ .int2, .int2, .bytea, .bytea, .bytea };

/// User `$1`'s confirmed address and their pending one with its end in Unix seconds, each
/// NULL when there is none, then their two choices (contact_choices.zig); a pending
/// address whose link has ended reads as none. No row when they never asked for one.
pub const ReadContact = query.Statement(
    "SELECT " ++ confirmed_fields ++ ", " ++ pending_fields ++
        ", extract(epoch FROM pending_ends_at)::int8, pending_ends_at > now(), leadership, alerts " ++
        "FROM contact_addresses WHERE user_id = $1",
    &.{.int8},
    &(sealed_types ++ sealed_types ++ [_]query.Type{ .int8, .bool, .bool, .bool }),
);

/// The parameter at which `SetPending`'s mail insert starts.
const mail_first: u32 = 8;

/// Stores user `$1`'s pending address (`$2` to `$6`, sealed) and its token's hash (`$7`),
/// ending in 24 hours, and queues its confirmation email (`$8` on, queue.zig's
/// `insertParameters`) in the same statement, once `contact_admit` and `mail_admit` let
/// it: either refusal fails the whole statement. Returns the user's ID.
pub const SetPending = query.Statement(
    std.fmt.comptimePrint(
        "WITH contact_admitted AS (SELECT contact_admit($1) AS who), {s}, " ++
            "contact_set AS (INSERT INTO contact_addresses AS c (user_id, " ++ pending_fields ++
            ", pending_token_hash, pending_ends_at, confirmations_day, confirmations) " ++
            "SELECT a.who, $2, $3, $4, $5, $6, $7, now() + interval '{d} hours', {s}, 1 " ++
            "FROM contact_admitted a, mail_queued " ++
            "ON CONFLICT (user_id) DO UPDATE SET pending_version = EXCLUDED.pending_version, " ++
            "pending_key_id = EXCLUDED.pending_key_id, pending_nonce = EXCLUDED.pending_nonce, " ++
            "pending_tag = EXCLUDED.pending_tag, pending_ciphertext = EXCLUDED.pending_ciphertext, " ++
            "pending_token_hash = EXCLUDED.pending_token_hash, pending_ends_at = EXCLUDED.pending_ends_at, " ++
            "confirmations = CASE WHEN c.confirmations_day = EXCLUDED.confirmations_day " ++
            "THEN c.confirmations + 1 ELSE 1 END, confirmations_day = EXCLUDED.confirmations_day " ++
            "RETURNING user_id) SELECT user_id FROM contact_set",
        .{ mail_queue.insertText(mail_first), token_hours, today },
    ),
    &([_]query.Type{.int8} ++ sealed_types ++ [_]query.Type{.bytea} ++ mail_queue.insert_parameter_types),
    &.{.int8},
);

/// User `$1`'s pending token's hash, the pending address's nonce, and whether its link
/// still works; no row when nothing is pending.
pub const ReadPending = query.Statement(
    "SELECT pending_token_hash, pending_nonce, pending_ends_at > now() FROM contact_addresses " ++
        "WHERE user_id = $1 AND pending_token_hash IS NOT NULL",
    &.{.int8},
    &.{ .bytea, .bytea, .bool },
);

const clear_pending = "pending_version = NULL, pending_key_id = NULL, pending_nonce = NULL, pending_tag = NULL, " ++
    "pending_ciphertext = NULL, pending_token_hash = NULL, pending_ends_at = NULL";

/// The audit entry a statement writes from its `rows` CTE, which returns `user_id`, with
/// `action` an SQL expression.
fn logged(comptime rows: []const u8, comptime action: []const u8) []const u8 {
    return "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) SELECT " ++
        rows ++ ".user_id, " ++ action ++ ", " ++ rows ++ ".user_id, '' FROM " ++ rows ++ ")";
}

/// Makes user `$1`'s pending address their confirmed one, when its token's hash is still
/// `$2` and its link still works, and writes "contact.confirmed" (no address before) or
/// "contact.changed" in the audit log. Returns the user's ID, or no row.
pub const Confirm = query.Statement(
    "WITH before AS (SELECT user_id, confirmed_version IS NOT NULL AS had FROM contact_addresses " ++
        "WHERE user_id = $1), " ++
        "contact_confirmed AS (UPDATE contact_addresses SET confirmed_version = pending_version, " ++
        "confirmed_key_id = pending_key_id, confirmed_nonce = pending_nonce, confirmed_tag = pending_tag, " ++
        "confirmed_ciphertext = pending_ciphertext, " ++ clear_pending ++ " " ++
        "WHERE user_id = $1 AND pending_token_hash = $2 AND pending_ends_at > now() RETURNING user_id), " ++
        logged("contact_confirmed", "(SELECT CASE WHEN had THEN 'contact.changed' ELSE 'contact.confirmed' END FROM before)") ++
        " SELECT user_id FROM contact_confirmed",
    &.{ .int8, .bytea },
    &.{.int8},
);

/// Clears user `$1`'s addresses and token, turns both choices off, drops any confirmation
/// email still queued for them, and writes "contact.removed" in the audit log when there
/// was an address. Returns how many rows it cleared: 0 or 1.
pub const Remove = query.Statement(
    std.fmt.comptimePrint(
        "WITH contact_removed AS (UPDATE contact_addresses SET confirmed_version = NULL, confirmed_key_id = NULL, " ++
            "confirmed_nonce = NULL, confirmed_tag = NULL, confirmed_ciphertext = NULL, {s}, {s} " ++
            "WHERE user_id = $1 AND (confirmed_version IS NOT NULL OR pending_version IS NOT NULL) RETURNING user_id), " ++
            "unsent AS (DELETE FROM mail_queue WHERE user_id = $1 AND kind = {d} AND key_used_at IS NULL), " ++
            "{s} SELECT count(*) FROM contact_removed",
        .{ clear_pending, choices.both_off, @backingInt(message.Kind.contact_confirm), logged("contact_removed", "'contact.removed'") },
    ),
    &.{.int8},
    &.{.int8},
);

/// A sealed address held in a fixed buffer: as `seal.seal` wrote it, or as read back.
pub const SealedAddress = struct {
    version: u8 = 0,
    key_id: u8 = 0,
    nonce: [seal.nonce_length]u8 = @splat(0),
    tag: [seal.tag_length]u8 = @splat(0),
    ciphertext: [address_size_max]u8 = @splat(0),
    len: u16 = 0,

    /// Copies a blob `seal.seal` made of an address.
    pub fn fromSealed(sealed: *const seal.Sealed) SealedAddress {
        assert(sealed.len >= address_size_min and sealed.len <= address_size_max);
        assert(sealed.version == seal.version);
        var held: SealedAddress = .{ .version = sealed.version, .key_id = sealed.key_id, .nonce = sealed.nonce, .tag = sealed.tag, .len = sealed.len };
        @memcpy(held.ciphertext[0..sealed.len], sealed.ciphertextSlice());
        return held;
    }

    /// Copies a blob read back, checking each length.
    pub fn fromStored(row: seal.Stored) RowError!SealedAddress {
        if (row.nonce.len != seal.nonce_length or row.tag.len != seal.tag_length) return error.ContactRowInvalid;
        const len = row.ciphertext.len;
        if (len < address_size_min or len > address_size_max) return error.ContactRowInvalid;
        var held: SealedAddress = .{ .version = row.version, .key_id = row.key_id, .len = @intCast(len) };
        @memcpy(&held.nonce, row.nonce);
        @memcpy(&held.tag, row.tag);
        @memcpy(held.ciphertext[0..len], row.ciphertext);
        assert(held.len >= address_size_min);
        return held;
    }

    pub fn stored(held: *const SealedAddress) seal.Stored {
        assert(held.len >= address_size_min and held.len <= address_size_max);
        return .{ .version = held.version, .key_id = held.key_id, .nonce = &held.nonce, .tag = &held.tag, .ciphertext = held.ciphertext[0..held.len] };
    }

    /// The five parameters of a sealed address, pointing into `held`.
    fn parameters(held: *const SealedAddress) [5]?query.Value {
        assert(held.len >= address_size_min and held.len <= address_size_max);
        assert(held.version == seal.version);
        return .{
            .{ .int2 = held.version },
            .{ .int2 = held.key_id },
            .{ .bytea = &held.nonce },
            .{ .bytea = &held.tag },
            .{ .bytea = held.ciphertext[0..held.len] },
        };
    }
};

/// Opens a sealed address for `user` into `out`; a blob that opens but isn't an address
/// is `error.AuthenticationFailed` too, since only the app seals these.
pub fn openAddress(keys: *const Keys, held: *const SealedAddress, user: users.UserId, out: *Address) seal.OpenError!void {
    assert(user > 0);
    out.wipe();
    errdefer out.wipe();
    const len = try seal.openBytes(keys, held.stored(), .contact_address, user, &out.bytes);
    out.len = @intCast(len);
    _ = parseAddress(out.slice()) catch return error.AuthenticationFailed;
    assert(out.len >= address_size_min);
}

pub const RowError = store.RowError || error{
    /// A sealed address read back whose parts are partly NULL or of the wrong lengths, a
    /// hash not 32 bytes, or a count not 0 or 1.
    ContactRowInvalid,
};

pub const JobError = users.Error || query.Error || RowError || error{
    /// The statement returned more than its one row.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

pub const Action = enum(u8) { read, set, read_pending, confirm, remove, choose, turn_off };

/// A pilot's two choices (contact_choices.zig).
pub const Choices = struct {
    leadership: bool = false,
    alerts: bool = false,
};

/// What `SetPending` stores and queues, sealed by the caller.
pub const Pending = struct {
    address: SealedAddress,
    token_hash: [hash_length]u8,
    mail: message.Sealed,
    /// The install's daily cap, from the config.
    day_cap: u32,
};

/// One Postgres job that runs one of the statements above for one user. Like the account
/// job (account.zig), it is a driver `Exchange` whose context is this struct: it must stay
/// where it is until the driver hands back its end. Wipe it once done: a set holds the
/// sealed email, which holds the token.
pub const Job = struct {
    action: Action,
    user: users.UserId,
    /// For `set`, what it stores; for `confirm`, `pending.address.nonce` names the address.
    pending: Pending = undefined,
    /// For `read`: what came back, and whether the row holds any address at all, a pending
    /// one whose link has ended included, so the page can offer to remove it.
    confirmed: ?SealedAddress = null,
    holds_any: bool = false,
    waiting: ?SealedAddress = null,
    waiting_ends: i64 = 0,
    /// For `read_pending`: the hash kept, and whether the link still works.
    kept_hash: [hash_length]u8 = @splat(0),
    live: bool = false,
    query: query.Query = undefined,
    rows: u8 = 0,
    /// For `remove`: whether there was anything to remove. For `choose` and `turn_off`:
    /// whether the row changed (`choose`: was saved).
    removed: bool = false,
    /// For `read`, the choices read back; for `choose`, the choices to save.
    choices: Choices = .{},
    /// For `turn_off`, the topic to turn off.
    topic: Topic = .leadership,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?JobError = null,

    /// A read, a pending read or a removal, set up in place: a job is too big to pass by value.
    pub fn initIn(job: *Job, action: Action, user: users.UserId) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(action != .set and action != .confirm);
        job.* = .{ .action = action, .user = user };
        // No field a later read of an empty answer could take is left undefined.
        job.pending.address = .{};
    }

    /// A set whose `pending` the caller fills in place before `exchange`: it holds the
    /// sealed email, too big to pass around by value. Returns where to fill it.
    pub fn initSetInPlace(job: *Job, user: users.UserId, day_cap: u32) *Pending {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(day_cap >= 1 and day_cap <= constants.mail_daily_limit);
        job.* = .{ .action = .set, .user = user };
        job.pending.day_cap = day_cap;
        job.pending.address = .{};
        job.pending.mail.len = 0;
        return &job.pending;
    }

    /// Saves `wanted` as the user's choices, set up in place.
    pub fn initChooseIn(job: *Job, user: users.UserId, wanted: Choices) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        job.* = .{ .action = .choose, .user = user, .choices = wanted };
        job.pending.address = .{};
    }

    /// Turns `topic` off for the user, set up in place.
    pub fn initTurnOffIn(job: *Job, user: users.UserId, topic: Topic) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        job.* = .{ .action = .turn_off, .user = user, .topic = topic };
        job.pending.address = .{};
    }

    /// Confirms the pending address whose token's hash `ReadPending` returned, set up in
    /// place. The hash, not the sealed address's nonce, names it: the re-encrypt sweep
    /// (src/tokens/sweep.zig) may give the address a new nonce between the two statements,
    /// but never a new token, and a newer request in between always does.
    pub fn initConfirmIn(job: *Job, user: users.UserId, kept_hash: *const [hash_length]u8) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        // A hash of all zeros is no SHA-256 a read returned.
        assert(!std.mem.allEqual(u8, kept_hash, 0));
        job.* = .{ .action = .confirm, .user = user };
        job.pending.address = .{};
        job.pending.token_hash = kept_hash.*;
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Job) driver.Exchange {
        assert(!self.done and self.rows == 0);
        assert(self.failure == null);
        // A set is filled before it goes: its address and its email are sealed.
        assert(self.action != .set or (self.pending.address.len >= address_size_min and self.pending.mail.len > 0));
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// Whether the statement returned its row, once the job ended well: the contact was
    /// read, the address set or confirmed, or a pending token read.
    pub fn found(self: *const Job) bool {
        assert(self.done and self.failure == null);
        assert(self.rows <= 1);
        return self.rows == 1;
    }

    /// What a refused set means for the pilot, once the job ended with `QueryRefused`.
    pub fn refusal(self: *const Job) ?Refusal {
        assert(self.done and self.action == .set);
        const sqlstate = self.sqlstate orelse return null;
        if (std.mem.eql(u8, &sqlstate, confirmations_sqlstate)) return .confirmations;
        // Two first requests at once: neither had a row for contact_admit to lock, so the
        // count's own check holds the fourth. The statement binds nothing else it checks.
        if (std.mem.eql(u8, &sqlstate, "23514")) return .confirmations;
        const mail = mail_queue.refusal(sqlstate) orelse return null;
        return switch (mail) {
            .queue_full => .queue_full,
            .person_cap => .person_cap,
            .install_cap => .install_cap,
            // The app's connections run READ COMMITTED: this is the server's fault, not the pilot's.
            .isolation => null,
        };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.rows == 0);
        self.query = self.startQuery(writer) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
        assert(writer.written().len > 0);
    }

    /// Writes the action's statement; the parameters point into `self`, which stays put
    /// while the writer holds them.
    fn startQuery(self: *Job, writer: *wire.Writer) JobError!query.Query {
        assert(!self.done and self.rows == 0);
        const id = (try users.listParameters(self.user))[0];
        switch (self.action) {
            .read => return query.startExtended(writer, ReadContact, &.{id}),
            .read_pending => return query.startExtended(writer, ReadPending, &.{id}),
            .remove => return query.startExtended(writer, Remove, &.{id}),
            .choose => return query.startExtended(writer, choices.SetChoices, &.{
                id, .{ .bool = self.choices.leadership }, .{ .bool = self.choices.alerts },
            }),
            .turn_off => return switch (self.topic) {
                .leadership => query.startExtended(writer, choices.TurnOff(.leadership), &.{id}),
                .alerts => query.startExtended(writer, choices.TurnOff(.alerts), &.{id}),
            },
            .confirm => return query.startExtended(writer, Confirm, &.{ id, .{ .bytea = &self.pending.token_hash } }),
            .set => {
                const parameters = self.setParameters(id);
                return query.startExtended(writer, SetPending, &parameters);
            },
        }
    }

    fn setParameters(self: *const Job, id: ?query.Value) SetPending.Parameters {
        assert(self.action == .set);
        assert(self.pending.mail.len > 0);
        const sealed = self.pending.address.parameters();
        const mail = mail_queue.insertParameters(&.{
            .user_id = self.user,
            .kind = .contact_confirm,
            .day_cap = self.pending.day_cap,
            .sealed = &self.pending.mail,
        });
        var parameters: SetPending.Parameters = undefined;
        parameters[0] = id;
        @memcpy(parameters[1..6], &sealed);
        parameters[6] = .{ .bytea = &self.pending.token_hash };
        @memcpy(parameters[mail_first - 1 ..], &mail);
        assert(parameters[mail_first - 1].?.int8 == parameters[0].?.int8);
        return parameters;
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.failure == null);
        assert(self.query.state != .done); // The driver hands nothing on after the end.
        _ = writer; // One statement: nothing more to send.
        const step = self.query.receive(frame) catch |err| return self.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                self.takeRow(&fields) catch |err| return self.fail(err);
                return .pending;
            },
            .done => |outcome| {
                self.done = true;
                if (outcome.sqlstate) |sqlstate| {
                    // The statement ended in the protocol: the connection stays usable.
                    self.sqlstate = sqlstate;
                    self.failure = error.QueryRefused;
                }
                return .{ .done = outcome.status };
            },
        }
    }

    fn takeRow(self: *Job, row: *query.Row) JobError!void {
        assert(!self.done);
        assert(self.rows <= 1);
        if (self.rows > 0) return error.RowsTooMany;
        switch (self.action) {
            .read => try self.takeContact(row),
            .read_pending => {
                const hash = (try row.field()) orelse return error.RowInvalid;
                const nonce = (try row.field()) orelse return error.RowInvalid;
                if (hash.len != hash_length or nonce.len != seal.nonce_length) return error.ContactRowInvalid;
                @memcpy(&self.kept_hash, hash);
                self.pending.address = .{};
                @memcpy(&self.pending.address.nonce, nonce);
                self.live = try decodeBool(try row.field());
            },
            .set, .confirm => {
                const bytes = (try row.field()) orelse return error.UserIdInvalid;
                const id = query.decodeInt(i64, bytes) catch return error.UserIdInvalid;
                if (id <= 0 or @as(u64, @intCast(id)) != self.user) return error.UserIdInvalid;
            },
            .remove, .choose, .turn_off => {
                const bytes = (try row.field()) orelse return error.RowInvalid;
                const count = query.decodeInt(i64, bytes) catch return error.RowInvalid;
                if (count < 0 or count > 1) return error.ContactRowInvalid;
                self.removed = count == 1;
            },
        }
        self.rows = 1;
        assert(self.rows == 1);
    }

    /// `ReadContact`'s row: each address, or none; a pending one only while its link works.
    fn takeContact(self: *Job, row: *query.Row) JobError!void {
        assert(self.action == .read and self.rows == 0);
        var fields: [10]?[]const u8 = undefined;
        for (&fields) |*field| field.* = try row.field();
        const ends = try row.field();
        const live = try row.field();
        self.choices = .{ .leadership = try decodeBool(try row.field()), .alerts = try decodeBool(try row.field()) };
        self.confirmed = try decodeOptional(fields[0..5].*);
        const waiting = try decodeOptional(fields[5..10].*);
        if (waiting) |_| {
            const ends_bytes = ends orelse return error.ContactRowInvalid;
            const ends_at = query.decodeInt(i64, ends_bytes) catch return error.RowInvalid;
            // A time the page can write: after 1970 and before the calendar's end.
            if (ends_at <= 0 or ends_at > tz.civil.time_max) return error.ContactRowInvalid;
            self.waiting_ends = ends_at;
            if (try decodeBool(live)) self.waiting = waiting;
        } else if (ends != null or live != null) {
            return error.ContactRowInvalid;
        }
        self.holds_any = self.confirmed != null or waiting != null;
        assert(self.waiting == null or self.holds_any);
        assert(self.waiting == null or self.waiting_ends > 0);
    }

    fn fail(self: *Job, err: JobError) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

/// Why a set changed nothing, in words a pilot reads.
pub const Refusal = enum(u8) {
    confirmations,
    person_cap,
    install_cap,
    queue_full,

    pub fn text(refusal: Refusal) []const u8 {
        const result: []const u8 = switch (refusal) {
            .confirmations => "You have asked for three confirmation emails today, so no email was sent. Try again tomorrow (UTC).",
            .person_cap => "This site has sent you as many emails as it sends one person in a day, so no email was sent. Try again tomorrow (UTC).",
            .install_cap => "This site has sent as many emails as it sends in a day, so no email was sent. Try again tomorrow (UTC).",
            .queue_full => "Too many emails are waiting to go out right now, so no email was sent. Try again in a few minutes.",
        };
        assert(result.len > 0 and result.len <= text_size_max);
        return result;
    }

    pub const text_size_max: u32 = 160;
};

/// The five fields of a sealed address: all NULL for none, else every one set and sized.
fn decodeOptional(fields: [5]?[]const u8) JobError!?SealedAddress {
    var nulls: u32 = 0;
    for (fields) |field| nulls += @intFromBool(field == null);
    if (nulls == fields.len) return null;
    if (nulls != 0) return error.ContactRowInvalid;
    const stored = try store.decodeSealed(fields);
    return try SealedAddress.fromStored(stored);
}

fn decodeBool(field: ?[]const u8) JobError!bool {
    const bytes = field orelse return error.RowInvalid;
    if (bytes.len != 1 or bytes[0] > 1) return error.RowInvalid;
    return bytes[0] == 1;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const test_backend = @import("../tokens/test_backend.zig");
const keys_file = @import("../tokens/keys.zig");

fn repeat(comptime byte: u8, comptime count: usize) [count]u8 {
    return @splat(byte);
}

test "contact: an address is checked by its rules and kept as typed" {
    const good = [_][]const u8{ "a@b.c", "Pilot.Name+eve@Example.ORG", "x@sub-1.example.co.uk" };
    for (good) |text| try testing.expectEqualStrings(text, (try parseAddress(text)).slice());
    const local_64 = repeat('l', 64) ++ "@example.org";
    _ = try parseAddress(local_64);
    const longest = "a@" ++ repeat('d', 248) ++ ".org";
    try testing.expectEqual(@as(usize, 254), longest.len);
    _ = try parseAddress(longest);
    const bad = [_][]const u8{
        "",          "a@",            "@b.c",        "ab",                      "a@b",
        "a@bc",      "a@b@c.d",       "a b@c.d",     "a@b.c ",                  "a\t@b.c",
        "a@.b.c",    "a@b.c.",        "a@b..c",      "\"a\"@b.c",               "a<b@c.d",
        "a@b.c\x7f", "a\xc3\xa9@b.c", "a@[1.2.3.4]", repeat('l', 65) ++ "@b.c", longest ++ "x",
        "a,b@c.d",   "a;b@c.d",       "a:b@c.d",     "a@b.c\r\n",               "a@b\\c.d",
    };
    for (bad) |text| try testing.expectError(error.AddressInvalid, parseAddress(text));
    var address = try parseAddress("a@b.c");
    address.wipe();
    try testing.expectEqual(@as(usize, 0), address.slice().len);
}

test "contact: a token reads back only in the one form a link carries it" {
    var token: [token_length]u8 = undefined;
    for (&token, 0..) |*byte, index| byte.* = @intCast(index * 7 + 3);
    const text = encodeToken(&token);
    try testing.expectEqualSlices(u8, &token, &decodeToken(&text).?);
    try testing.expect(decodeToken(text[0..42]) == null);
    try testing.expect(decodeToken(&text ++ "A") == null);
    var plus = text;
    plus[0] = '+';
    try testing.expect(decodeToken(&plus) == null);
    // The last character carries two spare bits, zero in the one form: any other is refused.
    const alphabet = std.base64.url_safe_alphabet_chars;
    const last = std.mem.findScalar(u8, &alphabet, text[42]).?;
    try testing.expectEqual(@as(usize, 0), last % 4);
    var spare = text;
    spare[42] = alphabet[last + 1];
    try testing.expect(decodeToken(&spare) == null);
    const kept = hashToken(&token);
    try testing.expect(tokenMatches(&token, &kept));
    var other = token;
    other[31] ^= 1;
    try testing.expect(!tokenMatches(&other, &kept));
}

test "contact: migration 10 keeps no address in the clear and holds three confirmations a day" {
    try testing.expect(std.mem.find(u8, schema_sql, "address text") == null);
    try testing.expect(std.mem.find(u8, schema_sql, "user_id int8 PRIMARY KEY REFERENCES users (id) ON DELETE CASCADE") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(pending_ciphertext) BETWEEN 3 AND 254") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(confirmed_nonce) = 24") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(pending_token_hash) = 32") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "confirmations BETWEEN 0 AND 3") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "IF coalesce(asked, 0) >= 3 THEN") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "USING ERRCODE = 'UE001'") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "FOR UPDATE;") != null);
}

test "contact: the set stores the address and queues its email in one statement" {
    try testing.expect(std.mem.startsWith(u8, SetPending.text, "WITH contact_admitted AS (SELECT contact_admit($1) AS who), mail_queued AS ("));
    try testing.expect(std.mem.find(u8, SetPending.text, "FROM mail_admit($8, $9)") != null);
    try testing.expect(std.mem.find(u8, SetPending.text, "FROM contact_admitted a, mail_queued ON CONFLICT") != null);
    try testing.expect(std.mem.find(u8, SetPending.text, "now() + interval '24 hours'") != null);
    try testing.expect(std.mem.find(u8, SetPending.text, "$16") == null);
    try testing.expectEqual(@as(usize, 15), SetPending.parameter_types.len);
    // Confirming is guarded by the hash the read returned, which the token was compared
    // with in the app, not by the sealed address's nonce, which the re-encrypt sweep changes.
    try testing.expect(std.mem.find(u8, Confirm.text, "pending_token_hash = $2 AND pending_ends_at > now()") != null);
    try testing.expect(std.mem.find(u8, Confirm.text, "AND pending_nonce") == null);
    try testing.expect(std.mem.find(u8, Confirm.text, "'contact.changed' ELSE 'contact.confirmed'") != null);
    // Only mail never tried goes: one the sweep claimed may be on its way, and counts.
    try testing.expect(std.mem.find(u8, Remove.text, "DELETE FROM mail_queue WHERE user_id = $1 AND kind = 1 AND key_used_at IS NULL)") != null);
    try testing.expect(std.mem.find(u8, Remove.text, "'contact.removed'") != null);
    // Removing the address turns both email choices off with it.
    try testing.expect(std.mem.find(u8, Remove.text, "confirmed_ciphertext = NULL, pending_version = NULL") != null);
    try testing.expect(std.mem.find(u8, Remove.text, "pending_ends_at = NULL, leadership = false, alerts = false WHERE") != null);
    // No audit entry carries the address: every detail is empty.
    for ([_][]const u8{ Confirm.text, Remove.text }) |text| {
        try testing.expect(std.mem.find(u8, text, ".user_id, '' FROM ") != null);
    }
}

const test_user: users.UserId = 7;

fn testKeys() !Keys {
    var keys: Keys = undefined;
    const file = keys_file.testFile(1, 3);
    try Keys.parse(&file, &keys);
    return keys;
}

fn testSealed(keys: *const Keys, text: []const u8) !SealedAddress {
    var random: message.TestRandom = .{};
    var sealed: seal.Sealed = undefined;
    try seal.seal(message.TestRandom, &random, keys, .contact_address, test_user, text, &sealed);
    return SealedAddress.fromSealed(&sealed);
}

/// A row of binary fields, NULL for null.
fn rowMessage(backend: *test_backend.Backend, fields: []const ?[]const u8) void {
    var body: [2048]u8 = undefined;
    var at: u32 = 2;
    std.mem.writeInt(i16, body[0..2], @intCast(fields.len), .big);
    for (fields) |field| {
        if (field) |bytes| {
            std.mem.writeInt(i32, body[at..][0..4], @intCast(bytes.len), .big);
            @memcpy(body[at + 4 ..][0..bytes.len], bytes);
            at += @intCast(4 + bytes.len);
        } else {
            std.mem.writeInt(i32, body[at..][0..4], -1, .big);
            at += 4;
        }
    }
    backend.message('D', body[0..at]);
}

fn sealedFields(held: *const SealedAddress, version: *[2]u8, key: *[2]u8) [5]?[]const u8 {
    std.mem.writeInt(i16, version, held.version, .big);
    std.mem.writeInt(i16, key, held.key_id, .big);
    return .{ version, key, &held.nonce, &held.tag, held.ciphertext[0..held.len] };
}

/// Starts `job`, feeds it `backend`, and returns whether the exchange failed.
fn runJob(job: *Job, backend: *const test_backend.Backend) !bool {
    var sent: [16 * 1024]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const exchange = job.exchange();
    try exchange.start(exchange.context, &writer);
    try testing.expect(writer.written().len > 0);
    _ = backend.feed(exchange.context, exchange.receive, &writer) catch return true;
    return false;
}

test "contact job: a read gives each address, and a pending one only while its link works" {
    var keys = try testKeys();
    defer keys.wipe();
    const confirmed = try testSealed(&keys, "old@example.org");
    const pending = try testSealed(&keys, "new@example.org");
    for ([_]bool{ true, false }) |live| {
        var backend: test_backend.Backend = .{};
        backend.head(&.{ 21, 21, 17, 17, 17, 21, 21, 17, 17, 17, 20, 16, 16, 16 });
        var v1: [2]u8 = undefined;
        var k1: [2]u8 = undefined;
        var v2: [2]u8 = undefined;
        var k2: [2]u8 = undefined;
        var ends: [8]u8 = undefined;
        std.mem.writeInt(i64, &ends, 1_800_000_000, .big);
        const fields = sealedFields(&confirmed, &v1, &k1) ++ sealedFields(&pending, &v2, &k2) ++
            [_]?[]const u8{ &ends, if (live) "\x01" else "\x00", "\x00", "\x01" };
        rowMessage(&backend, &fields);
        backend.end("SELECT 1\x00");
        var job: Job = undefined;
        job.initIn(.read, test_user);
        try testing.expect(!try runJob(&job, &backend));
        try testing.expect(job.found());
        try testing.expect(!job.choices.leadership and job.choices.alerts);
        var address: Address = .{};
        try openAddress(&keys, &job.confirmed.?, test_user, &address);
        try testing.expectEqualStrings("old@example.org", address.slice());
        try testing.expectEqual(live, job.waiting != null);
        // A link that ended hides its address, but the row still holds one to remove.
        try testing.expect(job.holds_any);
        if (live) {
            try openAddress(&keys, &job.waiting.?, test_user, &address);
            try testing.expectEqualStrings("new@example.org", address.slice());
            try testing.expectEqual(@as(i64, 1_800_000_000), job.waiting_ends);
        }
        // Bound to its user: it never opens as anyone else's.
        try testing.expectError(error.AuthenticationFailed, openAddress(&keys, &job.confirmed.?, test_user + 1, &address));
    }
}

test "contact job: a pending address's end outside the calendar the page writes is refused" {
    var keys = try testKeys();
    defer keys.wipe();
    const pending = try testSealed(&keys, "new@example.org");
    for ([_]i64{ 0, tz.civil.time_max + 1 }) |ends_at| {
        var backend: test_backend.Backend = .{};
        backend.head(&.{ 21, 21, 17, 17, 17, 21, 21, 17, 17, 17, 20, 16, 16, 16 });
        var v: [2]u8 = undefined;
        var k: [2]u8 = undefined;
        var ends: [8]u8 = undefined;
        std.mem.writeInt(i64, &ends, ends_at, .big);
        const fields = @as([5]?[]const u8, @splat(null)) ++ sealedFields(&pending, &v, &k) ++ [_]?[]const u8{ &ends, "\x01", "\x00", "\x00" };
        rowMessage(&backend, &fields);
        backend.end("SELECT 1\x00");
        var job: Job = undefined;
        job.initIn(.read, test_user);
        try testing.expect(try runJob(&job, &backend));
        try testing.expectEqual(error.ContactRowInvalid, job.failure.?);
    }
}

test "contact job: a read of no row, or of a partly NULL address, is told apart" {
    var none: test_backend.Backend = .{};
    none.head(&.{ 21, 21, 17, 17, 17, 21, 21, 17, 17, 17, 20, 16, 16, 16 });
    none.end("SELECT 0\x00");
    var job: Job = undefined;
    job.initIn(.read, test_user);
    try testing.expect(!try runJob(&job, &none));
    try testing.expect(!job.found() and job.confirmed == null and job.waiting == null);

    var keys = try testKeys();
    defer keys.wipe();
    const confirmed = try testSealed(&keys, "old@example.org");
    var partly: test_backend.Backend = .{};
    partly.head(&.{ 21, 21, 17, 17, 17, 21, 21, 17, 17, 17, 20, 16, 16, 16 });
    var v: [2]u8 = undefined;
    var k: [2]u8 = undefined;
    var fields = sealedFields(&confirmed, &v, &k) ++ @as([7]?[]const u8, @splat(null)) ++ [_]?[]const u8{ "\x00", "\x00" };
    fields[2] = null;
    rowMessage(&partly, &fields);
    partly.end("SELECT 1\x00");
    job.initIn(.read, test_user);
    try testing.expect(try runJob(&job, &partly));
    try testing.expectEqual(error.ContactRowInvalid, job.failure.?);
}

test "contact job: a choice read back that isn't a bool is refused" {
    var keys = try testKeys();
    defer keys.wipe();
    const confirmed = try testSealed(&keys, "old@example.org");
    for ([_]?[]const u8{ null, "\x02", "" }) |choice| {
        var backend: test_backend.Backend = .{};
        backend.head(&.{ 21, 21, 17, 17, 17, 21, 21, 17, 17, 17, 20, 16, 16, 16 });
        var v: [2]u8 = undefined;
        var k: [2]u8 = undefined;
        const fields = sealedFields(&confirmed, &v, &k) ++ @as([7]?[]const u8, @splat(null)) ++ [_]?[]const u8{ "\x01", choice };
        rowMessage(&backend, &fields);
        backend.end("SELECT 1\x00");
        var job: Job = undefined;
        job.initIn(.read, test_user);
        try testing.expect(try runJob(&job, &backend));
        try testing.expectEqual(error.RowInvalid, job.failure.?);
    }
}

test "contact job: a choices save and a turn-off bind their values and read their count" {
    const cases = [_]struct { choose: bool, count: i64 }{
        .{ .choose = true, .count = 1 },  .{ .choose = true, .count = 0 },
        .{ .choose = false, .count = 1 }, .{ .choose = false, .count = 0 },
    };
    for (cases) |case| {
        var job: Job = undefined;
        if (case.choose) job.initChooseIn(test_user, .{ .leadership = true }) else job.initTurnOffIn(test_user, .alerts);
        var backend: test_backend.Backend = .{};
        backend.head(&.{20});
        backend.idRow(case.count);
        backend.end("SELECT 1\x00");
        var buffer: [4096]u8 = undefined;
        var writer: wire.Writer = .init(&buffer);
        const exchange = job.exchange();
        try exchange.start(exchange.context, &writer);
        const sql = if (case.choose) choices.SetChoices.text else choices.TurnOff(.alerts).text;
        try testing.expect(std.mem.find(u8, writer.written(), sql) != null);
        _ = try backend.feed(exchange.context, exchange.receive, &writer);
        try testing.expect(job.done and job.failure == null);
        try testing.expectEqual(case.count == 1, job.removed);
    }
    // A count past one row is refused.
    var job: Job = undefined;
    job.initTurnOffIn(test_user, .leadership);
    var backend: test_backend.Backend = .{};
    backend.head(&.{20});
    backend.idRow(2);
    backend.end("SELECT 1\x00");
    try testing.expect(try runJob(&job, &backend));
    try testing.expectEqual(error.ContactRowInvalid, job.failure.?);
}

/// Sets `job` up as a set, as the login fills it.
fn testSet(job: *Job, keys: *const Keys) !void {
    var random: message.TestRandom = .{};
    const pending = job.initSetInPlace(test_user, 300);
    pending.address = try testSealed(keys, "new@example.org");
    pending.token_hash = @splat(9);
    const mail: message.Message = .{ .recipient = "new@example.org", .subject = "Confirm", .text = "Open the link." };
    try message.sealMessage(message.TestRandom, &random, keys, .contact_confirm, test_user, &mail, &pending.mail);
}

test "contact job: a set binds the address, the hash and the email for one user" {
    var keys = try testKeys();
    defer keys.wipe();
    var job: Job = undefined;
    try testSet(&job, &keys);
    const pending = &job.pending;
    const parameters = job.setParameters((try users.listParameters(test_user))[0]);
    try testing.expectEqual(@as(i64, 7), parameters[0].?.int8);
    try testing.expectEqualSlices(u8, &pending.address.nonce, parameters[3].?.bytea);
    try testing.expectEqualSlices(u8, &pending.token_hash, parameters[6].?.bytea);
    try testing.expectEqual(@as(i64, 7), parameters[7].?.int8);
    try testing.expectEqual(@as(i32, 300), parameters[8].?.int4);
    try testing.expectEqual(@as(i16, 1), parameters[9].?.int2);

    var backend: test_backend.Backend = .{};
    backend.head(&.{20});
    backend.idRow(7);
    backend.end("SELECT 1\x00");
    try testing.expect(!try runJob(&job, &backend));
    try testing.expect(job.found());

    // Each refusal names its reason; one no pilot can act on names none.
    const cases = [_]struct { code: []const u8, refusal: ?Refusal }{
        .{ .code = "UE001", .refusal = .confirmations },
        // The characters cap's code is not this one's.
        .{ .code = "UC001", .refusal = null },
        .{ .code = "UM001", .refusal = .queue_full },
        .{ .code = "UM002", .refusal = .person_cap },
        .{ .code = "UM003", .refusal = .install_cap },
        .{ .code = "UM004", .refusal = null },
        .{ .code = "23514", .refusal = .confirmations },
        .{ .code = "23505", .refusal = null },
    };
    for (cases) |case| {
        var refused: test_backend.Backend = .{};
        var error_body: [64]u8 = undefined;
        const body = try std.fmt.bufPrint(&error_body, "SERROR\x00C{s}\x00Mno\x00\x00", .{case.code});
        refused.message('E', body);
        refused.message('Z', "I");
        try testSet(&job, &keys);
        try testing.expect(!try runJob(&job, &refused));
        try testing.expectEqual(error.QueryRefused, job.failure.?);
        try testing.expectEqual(case.refusal, job.refusal());
        if (case.refusal) |reason| try testing.expect(reason.text().len <= Refusal.text_size_max);
    }
}

test "contact job: a set's row naming another user fails the job" {
    var keys = try testKeys();
    defer keys.wipe();
    var backend: test_backend.Backend = .{};
    backend.head(&.{20});
    backend.idRow(8);
    backend.end("SELECT 1\x00");
    var job: Job = undefined;
    try testSet(&job, &keys);
    try testing.expect(try runJob(&job, &backend));
    try testing.expectEqual(error.UserIdInvalid, job.failure.?);
}

test "contact job: the pending read gives the hash and nonce, and confirm names that nonce" {
    var backend: test_backend.Backend = .{};
    backend.head(&.{ 17, 17, 16 });
    const hash: [hash_length]u8 = @splat(5);
    const nonce: [seal.nonce_length]u8 = @splat(6);
    rowMessage(&backend, &.{ &hash, &nonce, "\x01" });
    backend.end("SELECT 1\x00");
    var job: Job = undefined;
    job.initIn(.read_pending, test_user);
    try testing.expect(!try runJob(&job, &backend));
    try testing.expect(job.found() and job.live);
    try testing.expectEqualSlices(u8, &hash, &job.kept_hash);
    try testing.expectEqualSlices(u8, &nonce, &job.pending.address.nonce);

    var short: test_backend.Backend = .{};
    short.head(&.{ 17, 17, 16 });
    rowMessage(&short, &.{ hash[0..31], &nonce, "\x01" });
    short.end("SELECT 1\x00");
    job.initIn(.read_pending, test_user);
    try testing.expect(try runJob(&job, &short));
    try testing.expectEqual(error.ContactRowInvalid, job.failure.?);

    var confirmed: test_backend.Backend = .{};
    confirmed.head(&.{20});
    confirmed.end("UPDATE 0\x00");
    job.initConfirmIn(test_user, &hash);
    try testing.expect(!try runJob(&job, &confirmed));
    try testing.expect(!job.found());
}

test "contact job: a removal reports whether there was anything to remove" {
    for ([_]i64{ 0, 1, 2 }) |count| {
        var backend: test_backend.Backend = .{};
        backend.head(&.{20});
        backend.idRow(count);
        backend.end("SELECT 1\x00");
        var job: Job = undefined;
        job.initIn(.remove, test_user);
        const failed = try runJob(&job, &backend);
        try testing.expectEqual(count == 2, failed);
        if (!failed) try testing.expectEqual(count == 1, job.removed);
    }
}

test "contact: the stand-in Postgres's copies of migration 10's limits agree" {
    const stand_in = @import("../pg/stand_in.zig");
    try testing.expectEqual(address_size_max, stand_in.contact_address_size_max);
    try testing.expectEqual(confirmations_daily_max, @as(u32, stand_in.contact_confirmations_max));
    try testing.expectEqualStrings(confirmations_sqlstate, stand_in.contact_confirmations_sqlstate);
    try testing.expectEqual(message.size_max, stand_in.mail_message_size_max);
    try testing.expectEqual(constants.mail_per_user_daily_max, @as(u32, stand_in.mail_per_user_daily_max));
}
