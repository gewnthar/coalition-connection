//! The mail queue's storage (roadmap core 65): migration 9, and the statements that queue,
//! claim, send, wait and drop a message.
//!
//! Job:
//!   Own migration 9. `mail_queue` holds one row per message waiting to go: the user, a kind
//!   fixed at compile time, the tries so far, when to try next, when to give up, the
//!   idempotency key and when it was first used, and the whole message (recipient, subject,
//!   text) sealed as one blob like a token (message.zig). The address and any one-time link
//!   are never in Postgres in the clear. `mail_days` counts, per UTC day, the emails each
//!   person was queued (user ID above zero) and the emails the install sent (user ID 0).
//!
//!   Queueing goes through `mail_admit`, a function the insert reads its user from, so no
//!   row is queued past the limits: the queue's `mail_queue_rows_max` rows, the person's
//!   `mail_per_user_daily_max` a day, and the install's daily cap (sent today and queued
//!   together). Each refusal is its own SQLSTATE, which the caller can show. The function
//!   takes a transaction-scoped advisory lock before it counts, and under READ COMMITTED,
//!   Postgres's default and the app's, each statement in it reads a fresh snapshot, so two
//!   racing inserts count one after the other; at any other isolation level it refuses.
//!
//!   A caller queues its message in its own statement, beside whatever else must not happen
//!   without it (a pending address and its confirmation email), with `insertText` as one of
//!   its CTEs and `insertParameters` as its parameters, as the groups statements write
//!   their audit entry. `Enqueue` is that CTE alone.
//!
//!   The sweep (sender.zig) claims due rows with FOR UPDATE SKIP LOCKED, which counts the
//!   try, schedules the next one (1, 5, 30 and 120 minutes) and keeps or renews the
//!   idempotency key in the same statement, so a send that succeeds just before the app
//!   stops is tried again with the same key. Nothing here does I/O: callers run each
//!   statement through the Postgres driver.
//!
//! Inputs:
//!   Sealed messages to queue; the fields of the rows `Claim` and `Expire` return
//!   (untrusted: read back from Postgres, so parsed with named errors).
//!
//! Outputs:
//!   Each statement's parameters, and each claimed row with its sealed blob, whose slices
//!   point into the row's fields and are valid only while the row is.
//!
//! Limits (src/constants.zig):
//!   mail_queue_rows_max, mail_per_user_daily_max, mail_message_size_max, mail_tries_max,
//!   mail_retry_minutes, mail_give_up_hours, mail_idempotency_seconds, mail_wait_seconds,
//!   mail_requests_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const seal = @import("../tokens/seal.zig");
const store = @import("../tokens/store.zig");
const message = @import("message.zig");
const Topic = @import("unsubscribe.zig").Topic;

pub const rows_max: u32 = constants.mail_queue_rows_max;
pub const per_user_daily_max: u32 = constants.mail_per_user_daily_max;
pub const tries_max: u8 = constants.mail_tries_max;
/// Rows one `Expire` drops at most; the rest go on the next sweeps.
pub const expire_rows_max: u32 = 16;

/// The SQLSTATEs `mail_admit` raises: the queue is full; the person was queued their
/// daily emails already; the install's daily cap is reached; the statement ran outside
/// READ COMMITTED. Codes of the app's own, in a class Postgres leaves to applications.
pub const full_sqlstate = "UM001";
pub const person_cap_sqlstate = "UM002";
pub const install_cap_sqlstate = "UM003";
pub const isolation_sqlstate = "UM004";

/// The advisory lock `mail_admit` holds while it counts: a number of this module's own.
const admit_lock: i64 = 0x6d61696c;

comptime {
    assert(rows_max > 0 and rows_max <= std.math.maxInt(i32));
    assert(per_user_daily_max > 0);
    assert(constants.mail_retry_minutes.len == tries_max - 1);
    assert(expire_rows_max > 0 and expire_rows_max <= 1000);
}

/// Each try's wait before the next, in minutes, as a Postgres array literal: the retry
/// minutes, then the last again for the final try, after which the row comes due only to
/// be dropped.
const retry_array = blk: {
    var text: []const u8 = "ARRAY[";
    for (constants.mail_retry_minutes) |minutes| text = text ++ std.fmt.comptimePrint("{d},", .{minutes});
    const last = constants.mail_retry_minutes[constants.mail_retry_minutes.len - 1];
    break :blk text ++ std.fmt.comptimePrint("{d}]", .{last});
};

/// Today, as `mail_days` counts days: the UTC date.
const today = "(now() AT TIME ZONE 'UTC')::date";

/// Migration 9: the queue, the daily counts, and the function that admits a message.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE mail_queue (
    \\    id int8 GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    \\    user_id int8 NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    kind int2 NOT NULL CHECK (kind BETWEEN 1 AND 255),
    \\    tries int2 NOT NULL DEFAULT 0 CHECK (tries BETWEEN 0 AND {d}),
    \\    next_try_at timestamptz NOT NULL DEFAULT now(),
    \\    give_up_at timestamptz NOT NULL DEFAULT now() + interval '{d} hours',
    \\    idempotency_key uuid NOT NULL DEFAULT gen_random_uuid(),
    \\    key_used_at timestamptz,
    \\    version int2 NOT NULL,
    \\    key_id int2 NOT NULL CHECK (key_id BETWEEN 0 AND 255),
    \\    nonce bytea NOT NULL CHECK (octet_length(nonce) = {d}),
    \\    tag bytea NOT NULL CHECK (octet_length(tag) = {d}),
    \\    ciphertext bytea NOT NULL CHECK (octet_length(ciphertext) BETWEEN 1 AND {d})
    \\);
    \\CREATE INDEX mail_queue_due ON mail_queue (next_try_at);
    \\CREATE INDEX mail_queue_by_key ON mail_queue (key_id);
    \\CREATE INDEX mail_queue_by_user ON mail_queue (user_id);
    \\CREATE TABLE mail_days (
    \\    day date NOT NULL,
    \\    user_id int8 NOT NULL CHECK (user_id >= 0),
    \\    count int4 NOT NULL CHECK (count >= 0),
    \\    PRIMARY KEY (day, user_id)
    \\);
    \\CREATE FUNCTION mail_admit(who int8, day_cap int4) RETURNS int8 LANGUAGE plpgsql AS $admit$
    \\DECLARE
    \\    queued int8;
    \\    sent int4;
    \\    mine int4;
    \\BEGIN
    \\    IF current_setting('transaction_isolation') <> 'read committed' THEN
    \\        RAISE EXCEPTION 'the mail caps need read committed' USING ERRCODE = '{s}';
    \\    END IF;
    \\    IF who IS NULL OR who <= 0 OR day_cap IS NULL OR day_cap < 1 THEN
    \\        RAISE EXCEPTION 'mail_admit needs a user and a cap' USING ERRCODE = '22023';
    \\    END IF;
    \\    PERFORM pg_advisory_xact_lock({d});
    \\    SELECT count(*) INTO queued FROM mail_queue;
    \\    IF queued >= {d} THEN
    \\        RAISE EXCEPTION 'the mail queue is full' USING ERRCODE = '{s}';
    \\    END IF;
    \\    SELECT coalesce(max(count), 0) INTO sent FROM mail_days WHERE day = {s} AND user_id = 0;
    \\    IF sent + queued >= day_cap THEN
    \\        RAISE EXCEPTION 'the daily email cap is reached' USING ERRCODE = '{s}';
    \\    END IF;
    \\    SELECT coalesce(max(count), 0) INTO mine FROM mail_days WHERE day = {s} AND user_id = who;
    \\    IF mine >= {d} THEN
    \\        RAISE EXCEPTION 'user % was queued {d} emails today', who USING ERRCODE = '{s}';
    \\    END IF;
    \\    INSERT INTO mail_days (day, user_id, count) VALUES ({s}, who, 1)
    \\        ON CONFLICT (day, user_id) DO UPDATE SET count = mail_days.count + 1;
    \\    RETURN who;
    \\END
    \\$admit$
, .{
    tries_max,          constants.mail_give_up_hours, seal.nonce_length,    seal.tag_length,
    message.size_max,   isolation_sqlstate,           admit_lock,           rows_max,
    full_sqlstate,      today,                        install_cap_sqlstate, today,
    per_user_daily_max, per_user_daily_max,           person_cap_sqlstate,  today,
});

/// The parameters `insertText` takes, in order from its first.
pub const insert_parameter_types = [_]query.Type{ .int8, .int4, .int2, .int2, .int2, .bytea, .bytea, .bytea };

/// The CTE that queues one message, for a caller's own statement: `mail_queued`, returning
/// the row's `id`, with its parameters numbered from `$first` in `insert_parameter_types`'
/// order (user, the install's daily cap, kind, version, key ID, nonce, tag, ciphertext).
/// `mail_admit` raises when a limit is reached, which fails the whole statement.
pub fn insertText(comptime first: u32) []const u8 {
    comptime assert(first >= 1);
    return comptime std.fmt.comptimePrint(
        "mail_queued AS (INSERT INTO mail_queue (user_id, kind, version, key_id, nonce, tag, ciphertext) " ++
            "SELECT admitted.who, ${d}, ${d}, ${d}, ${d}, ${d}, ${d} FROM mail_admit(${d}, ${d}) AS admitted (who) RETURNING id)",
        .{ first + 2, first + 3, first + 4, first + 5, first + 6, first + 7, first, first + 1 },
    );
}

/// Whether the row in `row` is still wanted: it names no topic, or its person's choice
/// for its topic (src/users/contact_choices.zig, migration 13) is on. A message with a
/// topic is never sent once its choice is off, and the expiry drops it.
fn wanted(comptime row: []const u8) []const u8 {
    comptime assert(row.len > 0);
    comptime assert(std.enums.values(Topic).len == 2);
    return comptime std.fmt.comptimePrint(
        "({s}.topic = 0 OR EXISTS (SELECT 1 FROM contact_addresses c WHERE c.user_id = {s}.user_id " ++
            "AND CASE {s}.topic WHEN {d} THEN c.leadership WHEN {d} THEN c.alerts ELSE false END))",
        .{ row, row, row, @backingInt(Topic.leadership), @backingInt(Topic.alerts) },
    );
}

comptime {
    // `wanted` names every topic there is.
    assert(std.enums.values(Topic).len == 2);
}

/// One message queued with a topic ($9, a `Topic`'s number), on its own: the parameters
/// of `insertText` first. Returns the new row's ID.
pub const EnqueueTopic = query.Statement(
    "WITH mail_queued AS (INSERT INTO mail_queue (user_id, kind, version, key_id, nonce, tag, ciphertext, topic) " ++
        "SELECT admitted.who, $3, $4, $5, $6, $7, $8, $9 FROM mail_admit($1, $2) AS admitted (who) RETURNING id) " ++
        "SELECT id FROM mail_queued",
    &(insert_parameter_types ++ [_]query.Type{.int2}),
    &.{.int8},
);

/// One message queued on its own. Returns the new row's ID.
pub const Enqueue = query.Statement(
    "WITH " ++ insertText(1) ++ " SELECT id FROM mail_queued",
    &insert_parameter_types,
    &.{.int8},
);

/// What `insertParameters` writes: the message sealed for its user and kind.
pub const Queued = struct {
    user_id: u64,
    kind: message.Kind,
    /// The install's daily cap, from the config.
    day_cap: u32,
    sealed: *const message.Sealed,
};

/// The parameters of `insertText` (and `Enqueue`), in their order.
pub fn insertParameters(queued: *const Queued) [insert_parameter_types.len]?query.Value {
    assert(queued.user_id > 0 and queued.user_id <= std.math.maxInt(i64));
    assert(queued.day_cap >= 1 and queued.day_cap <= constants.mail_daily_limit);
    assert(queued.sealed.len > 0 and queued.sealed.len <= message.size_max);
    return .{
        .{ .int8 = @intCast(queued.user_id) },
        .{ .int4 = @intCast(queued.day_cap) },
        .{ .int2 = @backingInt(queued.kind) },
        .{ .int2 = seal.version },
        .{ .int2 = queued.sealed.key_id },
        .{ .bytea = &queued.sealed.nonce },
        .{ .bytea = &queued.sealed.tag },
        .{ .bytea = queued.sealed.ciphertextSlice() },
    };
}

/// What a refused queueing means for the caller, by its SQLSTATE; null for any other.
pub const Refusal = enum { queue_full, person_cap, install_cap, isolation };

pub fn refusal(sqlstate: [5]u8) ?Refusal {
    const codes = [_]struct { code: *const [5]u8, refusal: Refusal }{
        .{ .code = full_sqlstate, .refusal = .queue_full },
        .{ .code = person_cap_sqlstate, .refusal = .person_cap },
        .{ .code = install_cap_sqlstate, .refusal = .install_cap },
        .{ .code = isolation_sqlstate, .refusal = .isolation },
    };
    for (codes) |entry| {
        if (std.mem.eql(u8, &sqlstate, entry.code)) return entry.refusal;
    }
    return null;
}

/// Rows the sweep holds (in flight, or answered with the answer not yet written back), by
/// ID, $1 to $n of `Expire` and $3 onwards of `Claim`; 0 for a slot that holds none.
/// Claiming or expiring such a row again would send it twice, or lose its answer.
pub const held_max: u32 = constants.mail_requests_max;

/// "AND id NOT IN ($first, ...)", one parameter per slot the sweep holds.
fn notHeld(comptime first: u32) []const u8 {
    comptime var text: []const u8 = "AND id NOT IN (";
    inline for (0..held_max) |index| {
        text = text ++ (if (index > 0) ", " else "") ++ std.fmt.comptimePrint("${d}", .{first + index});
    }
    return text ++ ")";
}

/// The held rows' parameter types.
const held_types: [held_max]query.Type = @splat(.int8);

/// Drops up to `expire_rows_max` rows past their give-up time, or done with their last try
/// and due again, or whose topic's choice is off, returning each one's kind, but none the
/// sweep holds; and forgets up to `expire_rows_max` daily counts older than yesterday.
pub const Expire = query.Statement(
    std.fmt.comptimePrint(
        "WITH mail_expired AS (DELETE FROM mail_queue WHERE id IN (SELECT id FROM mail_queue " ++
            "WHERE (give_up_at <= now() OR (tries >= {d} AND next_try_at <= now()) OR NOT {s}) {s} ORDER BY id LIMIT {d} " ++
            "FOR UPDATE SKIP LOCKED) RETURNING kind), " ++
            // Each old count by its row, found through the key's leading day: a range on a
            // stable time would be judged a third of the table, and read whole.
            "old_days AS (DELETE FROM mail_days WHERE ctid = ANY (ARRAY(SELECT ctid FROM mail_days WHERE day < {s} - 1 " ++
            "ORDER BY day LIMIT {d}))) SELECT kind FROM mail_expired",
        .{ tries_max, wanted("mail_queue"), notHeld(1), expire_rows_max, today, expire_rows_max },
    ),
    &held_types,
    &.{.int2},
);

/// Claims up to $1 due rows the sweep doesn't hold, and no more than the install may still
/// send today under $2, the cap less the sends still out, and none whose topic's choice is
/// off: counts the try, sets the next one by `mail_retry_minutes`, and keeps the
/// idempotency key, or makes a new one when the current one was first used more than
/// `mail_idempotency_seconds` ago. Returns each claimed row as sent.
pub const Claim = query.Statement(
    std.fmt.comptimePrint(
        "WITH mail_claimed AS (SELECT id FROM mail_queue WHERE next_try_at <= now() AND give_up_at > now() " ++
            "AND tries < {d} AND {s} {s} ORDER BY next_try_at, id LIMIT least($1, greatest(0, $2 - (SELECT coalesce(max(count), 0) " ++
            "FROM mail_days WHERE day = {s} AND user_id = 0))) FOR UPDATE SKIP LOCKED) " ++
            "UPDATE mail_queue q SET tries = q.tries + 1, " ++
            "next_try_at = now() + make_interval(mins => ({s})[q.tries + 1]), " ++
            "idempotency_key = CASE WHEN q.key_used_at <= now() - interval '{d} seconds' THEN gen_random_uuid() " ++
            "ELSE q.idempotency_key END, " ++
            "key_used_at = CASE WHEN q.key_used_at IS NULL OR q.key_used_at <= now() - interval '{d} seconds' " ++
            "THEN now() ELSE q.key_used_at END " ++
            "FROM mail_claimed c WHERE q.id = c.id " ++
            "RETURNING q.id, q.user_id, q.kind, q.idempotency_key::text, q.version, q.key_id, q.nonce, q.tag, q.ciphertext, q.topic",
        .{ tries_max, wanted("mail_queue"), notHeld(3), today, retry_array, constants.mail_idempotency_seconds, constants.mail_idempotency_seconds },
    ),
    &([_]query.Type{ .int4, .int4 } ++ held_types),
    &.{ .int8, .int8, .int2, .text, .int2, .int2, .bytea, .bytea, .bytea, .int2 },
);

/// A message the service accepted: deletes its row and counts it for the install's day.
/// Returns how many rows it deleted (0 when another sweep got there first).
pub const Sent = query.Statement(
    "WITH mail_sent AS (DELETE FROM mail_queue WHERE id = $1 RETURNING id), " ++
        "counted AS (INSERT INTO mail_days (day, user_id, count) SELECT " ++ today ++ ", 0, 1 FROM mail_sent " ++
        "ON CONFLICT (day, user_id) DO UPDATE SET count = mail_days.count + 1) SELECT count(*) FROM mail_sent",
    &.{.int8},
    &.{.int8},
);

/// A message the service refused for good: deletes its row. Returns the rows deleted.
pub const Drop = query.Statement(
    "WITH mail_dropped AS (DELETE FROM mail_queue WHERE id = $1 RETURNING id) SELECT count(*) FROM mail_dropped",
    &.{.int8},
    &.{.int8},
);

/// A message that waits `mail_wait_seconds` for credits or for the key to be accepted
/// again: its try is given back. Returns the rows changed.
pub const Wait = query.Statement(
    std.fmt.comptimePrint(
        "WITH mail_waiting AS (UPDATE mail_queue SET next_try_at = now() + interval '{d} seconds', " ++
            "tries = greatest(tries - 1, 0) WHERE id = $1 RETURNING id) SELECT count(*) FROM mail_waiting",
        .{constants.mail_wait_seconds},
    ),
    &.{.int8},
    &.{.int8},
);

pub const RowError = store.RowError || error{
    /// A row or kind ID read back that is not above zero, or a kind this build doesn't know.
    MailRowInvalid,
    /// A sealed blob read back that is empty or longer than `mail_message_size_max`.
    MailSealedLengthWrong,
};

/// The length of a version 4 UUID in text: 8-4-4-4-12 hex digits.
pub const uuid_text_length: u32 = 36;

/// A claimed row, as read back. The sealed parts point into the row's fields.
pub const Claimed = struct {
    id: u64,
    user_id: u64,
    kind: message.Kind,
    idempotency_key: [uuid_text_length]u8,
    stored: seal.Stored,
    /// Null for a message with no topic.
    topic: ?Topic,
};

/// Reads a `Claim` row's ID alone, so a row whose other fields don't read can still be
/// dropped by its ID.
pub fn decodeClaimedId(field: ?[]const u8) RowError!u64 {
    const id = try positive(field);
    return id;
}

/// The columns a `Claim` row holds.
pub const claimed_columns: u32 = 10;

/// Reads one `Claim` row's ten fields.
pub fn decodeClaimed(fields: [claimed_columns]?[]const u8) RowError!Claimed {
    const id = try positive(fields[0]);
    const user_id = try positive(fields[1]);
    const kind_bytes = fields[2] orelse return error.RowInvalid;
    const kind_value = query.decodeInt(i16, kind_bytes) catch return error.RowInvalid;
    const kind = message.Kind.fromInt(kind_value) orelse return error.MailRowInvalid;
    const key_text = fields[3] orelse return error.RowInvalid;
    if (!uuidValid(key_text)) return error.MailRowInvalid;
    const stored = try store.decodeSealed(fields[4..9].*);
    if (stored.ciphertext.len == 0 or stored.ciphertext.len > message.size_max) return error.MailSealedLengthWrong;
    const topic_bytes = fields[9] orelse return error.RowInvalid;
    const topic_value = query.decodeInt(i16, topic_bytes) catch return error.RowInvalid;
    const topic: ?Topic = if (topic_value == 0) null else Topic.fromInt(topic_value) orelse return error.MailRowInvalid;
    var claimed: Claimed = .{
        .id = id,
        .user_id = user_id,
        .kind = kind,
        .idempotency_key = undefined,
        .stored = stored,
        .topic = topic,
    };
    @memcpy(&claimed.idempotency_key, key_text);
    assert(claimed.id > 0 and claimed.user_id > 0);
    return claimed;
}

/// Reads one `Expire` row: the dropped message's kind as a number, which the log line
/// names, whether or not this build knows it.
pub fn decodeExpired(field: ?[]const u8) RowError!i16 {
    const bytes = field orelse return error.RowInvalid;
    const value = query.decodeInt(i16, bytes) catch return error.RowInvalid;
    if (value < 1) return error.MailRowInvalid;
    return value;
}

/// Reads the count `Sent`, `Drop` and `Wait` return: 0 or 1.
pub fn decodeChanged(field: ?[]const u8) RowError!u1 {
    const bytes = field orelse return error.RowInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.RowInvalid;
    if (value < 0 or value > 1) return error.MailRowInvalid;
    const changed: u1 = @intCast(value);
    return changed;
}

fn positive(field: ?[]const u8) RowError!u64 {
    const bytes = field orelse return error.RowInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.RowInvalid;
    if (value <= 0) return error.MailRowInvalid;
    const result: u64 = @intCast(value);
    return result;
}

/// Lower-case hex in the 8-4-4-4-12 shape, as Postgres prints a uuid.
pub fn uuidValid(text: []const u8) bool {
    assert(uuid_text_length == 36);
    if (text.len != uuid_text_length) return false;
    for (text, 0..) |byte, index| {
        const dash = index == 8 or index == 13 or index == 18 or index == 23;
        if (dash) {
            if (byte != '-') return false;
        } else if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) {
            return false;
        }
    }
    return true;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn int2Bytes(value: i16) [2]u8 {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &bytes, value, .big);
    return bytes;
}

fn int8Bytes(value: i64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .big);
    return bytes;
}

test "queue: the schema keeps no address in the clear and admits through one function" {
    try testing.expect(std.mem.find(u8, schema_sql, "recipient") == null);
    try testing.expect(std.mem.find(u8, schema_sql, "address") == null);
    try testing.expect(std.mem.find(u8, schema_sql, "ON DELETE CASCADE") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "pg_advisory_xact_lock(") != null);
    for ([_]*const [5]u8{ full_sqlstate, person_cap_sqlstate, install_cap_sqlstate, isolation_sqlstate }) |code| {
        try testing.expect(std.mem.find(u8, schema_sql, "USING ERRCODE = '" ++ code.* ++ "'") != null);
    }
    try testing.expect(std.mem.find(u8, schema_sql, "IF queued >= 4096 THEN") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "IF mine >= 10 THEN") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "interval '24 hours'") != null);
}

test "queue: the insert CTE numbers its parameters from the caller's first" {
    const text = insertText(4);
    try testing.expect(std.mem.startsWith(u8, text, "mail_queued AS (INSERT INTO mail_queue "));
    try testing.expect(std.mem.find(u8, text, "FROM mail_admit($4, $5) AS admitted (who)") != null);
    try testing.expect(std.mem.find(u8, text, "SELECT admitted.who, $6, $7, $8, $9, $10, $11 FROM") != null);
    try testing.expect(std.mem.find(u8, text, "$3") == null and std.mem.find(u8, text, "$12") == null);
    try testing.expect(std.mem.startsWith(u8, Enqueue.text, "WITH mail_queued AS ("));
    try testing.expect(std.mem.find(u8, Enqueue.text, "mail_admit($1, $2)") != null);
}

test "queue: the claim keeps a key for fifteen minutes and schedules each retry" {
    try testing.expect(std.mem.find(u8, Claim.text, "FOR UPDATE SKIP LOCKED") != null);
    try testing.expect(std.mem.find(u8, Claim.text, "ARRAY[1,5,30,120,120]") != null);
    try testing.expect(std.mem.find(u8, Claim.text, "interval '900 seconds'") != null);
    try testing.expect(std.mem.find(u8, Claim.text, "AND tries < 5 ") != null);
    try testing.expect(std.mem.find(u8, Expire.text, "tries >= 5 AND next_try_at <= now()) OR NOT (mail_queue.topic = 0 ") != null);
    try testing.expect(std.mem.find(u8, Expire.text, "ELSE false END))) AND id NOT IN ($1, $2) ") != null);
    try testing.expect(std.mem.find(u8, Claim.text, "AND tries < 5 AND (mail_queue.topic = 0 ") != null);
    try testing.expect(std.mem.find(u8, Claim.text, "ELSE false END)) AND id NOT IN ($3, $4) ORDER BY") != null);
    try testing.expectEqual(@as(usize, 2 + held_max), Claim.parameter_types.len);
    try testing.expectEqual(@as(usize, held_max), Expire.parameter_types.len);
    try testing.expect(std.mem.find(u8, Wait.text, "interval '3600 seconds'") != null);
}

test "queue: parameters carry the sealed message for its user and kind" {
    var sealed: message.Sealed = undefined;
    sealed.key_id = 3;
    sealed.len = 5;
    sealed.nonce = @splat(1);
    sealed.tag = @splat(2);
    @memcpy(sealed.ciphertext[0..5], "abcde");
    const parameters = insertParameters(&.{ .user_id = 7, .kind = .contact_confirm, .day_cap = 300, .sealed = &sealed });
    try testing.expectEqual(@as(i64, 7), parameters[0].?.int8);
    try testing.expectEqual(@as(i32, 300), parameters[1].?.int4);
    try testing.expectEqual(@as(i16, 1), parameters[2].?.int2);
    try testing.expectEqual(@as(i16, 3), parameters[4].?.int2);
    try testing.expectEqualStrings("abcde", parameters[7].?.bytea);
}

test "queue: refusals are named by their SQLSTATE" {
    try testing.expectEqual(@as(?Refusal, .queue_full), refusal(full_sqlstate.*));
    try testing.expectEqual(@as(?Refusal, .person_cap), refusal(person_cap_sqlstate.*));
    try testing.expectEqual(@as(?Refusal, .install_cap), refusal(install_cap_sqlstate.*));
    try testing.expectEqual(@as(?Refusal, .isolation), refusal(isolation_sqlstate.*));
    try testing.expectEqual(@as(?Refusal, null), refusal("23505".*));
}

test "queue: claimed rows are read back with named errors" {
    const id = int8Bytes(5);
    const user = int8Bytes(9);
    const kind = int2Bytes(1);
    const version = int2Bytes(1);
    const key = int2Bytes(2);
    const nonce: [24]u8 = @splat(0);
    const tag: [16]u8 = @splat(0);
    const uuid = "0f1e2d3c-4b5a-4687-9a0b-c1d2e3f40516";
    const no_topic = int2Bytes(0);
    const good = [claimed_columns]?[]const u8{ &id, &user, &kind, uuid, &version, &key, &nonce, &tag, "x", &no_topic };
    const claimed = try decodeClaimed(good);
    try testing.expectEqual(@as(?Topic, null), claimed.topic);
    try testing.expectEqual(@as(u64, 5), claimed.id);
    try testing.expectEqual(@as(u64, 9), claimed.user_id);
    try testing.expectEqualStrings(uuid, &claimed.idempotency_key);

    var bad = good;
    const zero = int8Bytes(0);
    bad[0] = &zero;
    try testing.expectError(error.MailRowInvalid, decodeClaimed(bad));
    bad = good;
    const unknown = int2Bytes(9);
    bad[2] = &unknown;
    try testing.expectError(error.MailRowInvalid, decodeClaimed(bad));
    bad = good;
    bad[3] = "0F1E2D3C-4B5A-4687-9A0B-C1D2E3F40516";
    try testing.expectError(error.MailRowInvalid, decodeClaimed(bad));
    bad = good;
    bad[8] = "";
    try testing.expectError(error.MailSealedLengthWrong, decodeClaimed(bad));
    bad = good;
    bad[1] = null;
    try testing.expectError(error.RowInvalid, decodeClaimed(bad));
    bad = good;
    const high_key = int2Bytes(256);
    bad[5] = &high_key;
    try testing.expectError(error.KeyIdInvalid, decodeClaimed(bad));
    // A topic this build knows is read; any other number, or none, is refused.
    bad = good;
    const alerts = int2Bytes(2);
    bad[9] = &alerts;
    try testing.expectEqual(@as(?Topic, .alerts), (try decodeClaimed(bad)).topic);
    const unknown_topic = int2Bytes(3);
    bad[9] = &unknown_topic;
    try testing.expectError(error.MailRowInvalid, decodeClaimed(bad));
    bad[9] = null;
    try testing.expectError(error.RowInvalid, decodeClaimed(bad));
}

test "queue: the claim and the expiry both judge a topic by its person's choice" {
    try testing.expect(std.mem.find(u8, Claim.text, "AND (mail_queue.topic = 0 OR EXISTS (SELECT 1 FROM contact_addresses c") != null);
    try testing.expect(std.mem.find(u8, Expire.text, "OR NOT (mail_queue.topic = 0 OR EXISTS") != null);
    try testing.expect(std.mem.find(u8, Claim.text, "WHEN 1 THEN c.leadership WHEN 2 THEN c.alerts ELSE false END") != null);
    try testing.expect(std.mem.endsWith(u8, Claim.text, "q.ciphertext, q.topic"));
}

test "queue: counts and kinds read back" {
    const one = int8Bytes(1);
    const two = int8Bytes(2);
    try testing.expectEqual(@as(u1, 1), try decodeChanged(&one));
    try testing.expectError(error.MailRowInvalid, decodeChanged(&two));
    try testing.expectError(error.RowInvalid, decodeChanged(null));
    const kind = int2Bytes(1);
    const zero = int2Bytes(0);
    try testing.expectEqual(@as(i16, 1), try decodeExpired(&kind));
    try testing.expectError(error.MailRowInvalid, decodeExpired(&zero));
    try testing.expect(uuidValid("00000000-0000-4000-8000-000000000000"));
    try testing.expect(!uuidValid("00000000-0000-4000-8000-00000000000"));
    try testing.expect(!uuidValid("00000000x0000-4000-8000-000000000000"));
}
