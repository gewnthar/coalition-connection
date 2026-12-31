//! Alerts in a Discord channel (roadmap core 73): migration 27, the webhook address check,
//! the statements, and the post and its answer.
//!
//! Job:
//!   A person pastes one webhook of a channel of theirs on /notifications. Only its ID (17
//!   to 20 digits) and token (letters, digits, - and _, at most 100) are taken from it, and
//!   only from https://discord.com, ptb.discord.com or canary.discord.com
//!   /api/webhooks/{id}/{token}; the app always posts to discord.com. The "id/token" is
//!   sealed with the token key, bound to the person, as a contact address is, and never
//!   shown again.
//!
//!   Migration 27 gives each chosen kind a third choice, `alert_choices.discord`; each
//!   alert a mark, `alerts.posting`, which the judging statement (src/alerts/watch.zig)
//!   sets while the kind is chosen for Discord and a webhook is set, so ticking the box
//!   later never posts older alerts; and `alert_hooks`, one row a person: the sealed
//!   webhook, when its next post may go (`due_at`, a partial index), the soonest Discord's
//!   rate limit allows (`not_before`), `marks` the judging statement made, failed `tries`,
//!   and whether a test post waits. `users.alert_hook_lost_at` says when Discord last
//!   answered that a webhook is gone.
//!
//!   A person's turn comes `alert_hook_gather_s` after their oldest marked alert, so one
//!   check's alerts go together. The sweep (src/alerts/hook_sweep.zig) takes the person
//!   whose turn came first (`Pick`), holding them `alert_hook_lease_s` so no other look
//!   takes them while their post is out: their timezone, the sealed webhook, how many
//!   alerts are marked and the newest, and the oldest `alert_hook_listed_max`. The post
//!   lists as many of those as fit in `alert_hook_content_max` bytes, oldest first, and
//!   says how many more are on the page. Then one statement writes what Discord answered:
//!   `Posted` unmarks the alerts up to the newest read; `Failed` (a server error or no
//!   answer) tries again after 1, 5 and 30 minutes, then unmarks them unsent; `Limited`
//!   (429) waits as Discord says, between `alert_hook_wait_min_s` and `_max_s`; `Gone`
//!   (404 or 401) forgets the webhook. Each changes the webhook's row only while it holds
//!   the nonce read, so a webhook replaced meanwhile keeps its own state.
//!
//!   Discord can't tell a repeat: a post whose answer was lost, or that was out when the
//!   app stopped, is posted again when its person's turn comes back, so it may go twice.
//!   That is decided here, on purpose: an alert is never lost for a lost answer.
//!
//!   Character names are the pilots' own text: Discord's Markdown in them is escaped, and
//!   the post allows no mentions.
//!
//! Inputs:
//!   A pasted address; rows read back (untrusted, decoded with named errors); the pool's
//!   result and the reply's bytes (untrusted).
//!
//! Outputs:
//!   Statement texts; the post's request; an `Answer`.
//!
//! Limits (src/constants.zig): alert_hook_gather_s, alert_hook_listed_max,
//! alert_hook_content_max, alert_hook_lease_s, alert_hook_retry_s, alert_hook_wait_min_s,
//! alert_hook_wait_max_s, alert_hook_test_gap_s, alert_hook_hold_s, alert_hook_url_size_max,
//! alert_hook_stored_size_max, alert_hook_request_size_max, alert_hook_reply_size_max.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const route = @import("../esi/route.zig");
const tls = @import("../net/tls.zig");
const reply = @import("../net/reply.zig");
const seal = @import("../tokens/seal.zig");
const store = @import("../tokens/store.zig");
const Keys = @import("../tokens/keys.zig").Keys;
const users = @import("../users/root.zig");
const account = @import("../users/account.zig");
const tz = @import("../tz/root.zig");
const kinds = @import("kinds.zig");
const mail = @import("mail.zig");

pub const listed_max: u32 = constants.alert_hook_listed_max;
pub const content_max: u32 = constants.alert_hook_content_max;
pub const url_size_max: u32 = constants.alert_hook_url_size_max;
pub const stored_size_max: u32 = constants.alert_hook_stored_size_max;
pub const request_size_max: u32 = constants.alert_hook_request_size_max;
pub const reply_size_max: u32 = constants.alert_hook_reply_size_max;
const gather_s: u32 = constants.alert_hook_gather_s;
const lease_s: u32 = constants.alert_hook_lease_s;
const retry_s = constants.alert_hook_retry_s;
const stale_s: u32 = constants.alert_mail_stale_s;
pub const wait_min_s: u32 = constants.alert_hook_wait_min_s;
pub const wait_max_s: u32 = constants.alert_hook_wait_max_s;

const id_digits_min: u32 = 17;
const id_digits_max: u32 = 20;
const token_size_max: u32 = 100;
const path_start = "/api/webhooks/";
const hosts_allowed = [_][]const u8{ "discord.com", "ptb.discord.com", "canary.discord.com" };

comptime {
    assert(listed_max > 0 and listed_max <= mail.listed_max);
    assert(id_digits_max + 1 + token_size_max <= stored_size_max and stored_size_max <= std.math.maxInt(u8));
    assert(retry_s.len == 3 and retry_s[0] < retry_s[1] and retry_s[1] < retry_s[2]);
    assert(wait_min_s >= 1 and wait_min_s < wait_max_s and gather_s > 0 and lease_s > 0);
}

// ---- The webhook -------------------------------------------------------------------------

/// A webhook as stored: "id/token". Wiped when done with.
pub const Webhook = struct {
    bytes: [stored_size_max]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(webhook: *const Webhook) []const u8 {
        assert(webhook.len > id_digits_min and webhook.len <= stored_size_max);
        return webhook.bytes[0..webhook.len];
    }

    pub fn wipe(webhook: *Webhook) void {
        std.crypto.secureZero(u8, &webhook.bytes);
        webhook.len = 0;
        assert(webhook.len <= stored_size_max);
    }
};

pub const WebhookError = error{
    /// Not https://discord.com/api/webhooks/{id}/{token} (or ptb. or canary.), with an ID
    /// of 17 to 20 digits and a token of letters, digits, - and _, at most 100.
    WebhookInvalid,
};

/// Takes the ID and token out of a pasted address, outer spaces trimmed, into `out`.
pub fn parseWebhook(pasted: []const u8, out: *Webhook) WebhookError!void {
    out.wipe();
    assert(url_size_max > stored_size_max);
    if (pasted.len > url_size_max) return error.WebhookInvalid;
    const text = std.mem.trim(u8, pasted, " \t\r\n");
    if (!std.mem.startsWith(u8, text, "https://")) return error.WebhookInvalid;
    const rest = text["https://".len..];
    const host_end = std.mem.findScalar(u8, rest, '/') orelse return error.WebhookInvalid;
    const host = rest[0..host_end];
    const known = for (hosts_allowed) |allowed| {
        if (std.mem.eql(u8, host, allowed)) break true;
    } else false;
    if (!known) return error.WebhookInvalid;
    const path = rest[host_end..];
    if (!std.mem.startsWith(u8, path, path_start)) return error.WebhookInvalid;
    try checkStored(path[path_start.len..]);
    const stored = path[path_start.len..];
    @memcpy(out.bytes[0..stored.len], stored);
    out.len = @intCast(stored.len);
    assert(out.len > id_digits_min);
}

/// Checks "id/token": what the form takes, and what a webhook opened from a row must be.
fn checkStored(stored: []const u8) WebhookError!void {
    if (stored.len > stored_size_max) return error.WebhookInvalid;
    const slash = std.mem.findScalar(u8, stored, '/') orelse return error.WebhookInvalid;
    const id = stored[0..slash];
    const token = stored[slash + 1 ..];
    if (id.len < id_digits_min or id.len > id_digits_max) return error.WebhookInvalid;
    for (id) |byte| if (!std.ascii.isDigit(byte)) return error.WebhookInvalid;
    // Twenty digits may pass a u64: Discord's IDs never do.
    const value = std.fmt.parseUnsigned(u64, id, 10) catch return error.WebhookInvalid;
    if (value == 0 or id[0] == '0') return error.WebhookInvalid;
    if (token.len == 0 or token.len > token_size_max) return error.WebhookInvalid;
    for (token) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.WebhookInvalid;
    }
    assert(id.len + 1 + token.len == stored.len);
    assert(std.mem.countScalar(u8, stored, '/') == 1);
}

/// A sealed webhook: a row's five columns, copied.
pub const SealedHook = struct {
    version: u8 = 0,
    key_id: u8 = 0,
    nonce: [seal.nonce_length]u8 = @splat(0),
    tag: [seal.tag_length]u8 = @splat(0),
    ciphertext: [stored_size_max]u8 = @splat(0),
    len: u8 = 0,

    pub fn fromSealed(sealed: *const seal.Sealed) SealedHook {
        assert(sealed.len > id_digits_min and sealed.len <= stored_size_max);
        assert(sealed.version == seal.version);
        var held: SealedHook = .{ .version = sealed.version, .key_id = sealed.key_id, .nonce = sealed.nonce, .tag = sealed.tag, .len = @intCast(sealed.len) };
        @memcpy(held.ciphertext[0..sealed.len], sealed.ciphertextSlice());
        return held;
    }

    /// Copies a blob read back, checking each length.
    pub fn fromStored(row: seal.Stored) RowError!SealedHook {
        if (row.nonce.len != seal.nonce_length or row.tag.len != seal.tag_length) return error.RowInvalid;
        const len = row.ciphertext.len;
        if (len <= id_digits_min or len > stored_size_max) return error.RowInvalid;
        var held: SealedHook = .{ .version = row.version, .key_id = row.key_id, .len = @intCast(len) };
        @memcpy(&held.nonce, row.nonce);
        @memcpy(&held.tag, row.tag);
        @memcpy(held.ciphertext[0..len], row.ciphertext);
        assert(held.len > id_digits_min);
        return held;
    }

    pub fn stored(held: *const SealedHook) seal.Stored {
        assert(held.len > id_digits_min and held.len <= stored_size_max);
        return .{ .version = held.version, .key_id = held.key_id, .nonce = &held.nonce, .tag = &held.tag, .ciphertext = held.ciphertext[0..held.len] };
    }
};

/// Seals `webhook` for `user` under the current key.
pub fn sealWebhook(comptime IO: type, io_instance: *IO, keys: *const Keys, user: u64, webhook: *const Webhook, out: *seal.Sealed) seal.SealError!void {
    assert(user > 0 and keys.count >= 1);
    try seal.seal(IO, io_instance, keys, .alert_hook, user, webhook.slice(), out);
    assert(out.len == webhook.len);
}

/// Opens `held` for `user` into `out`, and checks it is still a webhook.
pub fn openWebhook(keys: *const Keys, held: *const SealedHook, user: u64, out: *Webhook) seal.OpenError!void {
    assert(user > 0 and keys.count >= 1);
    out.wipe();
    errdefer out.wipe();
    const len = try seal.openBytes(keys, held.stored(), .alert_hook, user, &out.bytes);
    checkStored(out.bytes[0..len]) catch return error.AuthenticationFailed;
    out.len = @intCast(len);
    assert(out.len == held.len);
}

// ---- Migration 27 and the statements ------------------------------------------------------

/// Migration 27.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE alert_choices ADD COLUMN discord boolean NOT NULL DEFAULT false;
    \\ALTER TABLE alerts ADD COLUMN posting boolean NOT NULL DEFAULT false;
    \\CREATE INDEX alerts_posting ON alerts (user_id, id) WHERE posting;
    \\CREATE INDEX alerts_posting_age ON alerts (made_at) WHERE posting;
    \\ALTER TABLE users ADD COLUMN alert_hook_lost_at timestamptz, ADD COLUMN alert_hook_tested_at timestamptz;
    \\CREATE TABLE alert_hooks (
    \\    user_id int8 PRIMARY KEY REFERENCES users (id) ON DELETE CASCADE,
    \\    version int2 NOT NULL,
    \\    key_id int2 NOT NULL CHECK (key_id BETWEEN 0 AND 255),
    \\    nonce bytea NOT NULL CHECK (octet_length(nonce) = {[nonce]d}),
    \\    tag bytea NOT NULL CHECK (octet_length(tag) = {[tag]d}),
    \\    ciphertext bytea NOT NULL CHECK (octet_length(ciphertext) BETWEEN 1 AND {[stored]d}),
    \\    set_at timestamptz NOT NULL DEFAULT now(),
    \\    due_at timestamptz,
    \\    not_before timestamptz,
    \\    marks int8 NOT NULL DEFAULT 0 CHECK (marks >= 0),
    \\    tries int2 NOT NULL DEFAULT 0 CHECK (tries BETWEEN 0 AND {[tries]d}),
    \\    testing boolean NOT NULL DEFAULT false,
    \\    posted_at timestamptz
    \\);
    \\CREATE INDEX alert_hooks_due ON alert_hooks (due_at, user_id) WHERE due_at IS NOT NULL;
    \\CREATE INDEX alert_hooks_by_key ON alert_hooks (key_id)
, .{ .nonce = seal.nonce_length, .tag = seal.tag_length, .stored = stored_size_max, .tries = retry_s.len });

/// SQL true while person `user`'s kind `kind` is chosen for Discord and a webhook is set:
/// an alert made now is marked.
pub fn postedSql(comptime user: []const u8, comptime kind: []const u8) []const u8 {
    return comptime "(EXISTS (SELECT 1 FROM alert_choices ch WHERE ch.user_id = " ++ user ++ " AND ch.kind = " ++ kind ++
        " AND ch.discord) AND EXISTS (SELECT 1 FROM alert_hooks hk WHERE hk.user_id = " ++ user ++ "))";
}

/// A CTE, `hook_due`, for the judging statement: for each person with alerts marked in
/// `told` (columns user_id, posting), counts the marks and gives them a turn unless they
/// have one: `gather_s` on, and no sooner than Discord allows.
pub const mark_due_sql = std.fmt.comptimePrint(
    "hook_due AS (UPDATE alert_hooks h SET marks = h.marks + t.marked, " ++
        "due_at = coalesce(h.due_at, greatest(now() + interval '{d} seconds', h.not_before)) " ++
        "FROM (SELECT user_id, count(*) AS marked FROM told WHERE posting GROUP BY user_id) t WHERE h.user_id = t.user_id)",
    .{gather_s},
);

/// `mark_due_sql` for a judge that may tell many alerts at once: each person's row is
/// found through its key, whatever the planner guesses of `told`.
pub const mark_due_keyed_sql = std.fmt.comptimePrint(
    "hook_due AS (UPDATE alert_hooks h SET marks = h.marks + (SELECT count(*) FROM told t WHERE t.user_id = h.user_id AND t.posting), " ++
        "due_at = coalesce(h.due_at, greatest(now() + interval '{d} seconds', h.not_before)) " ++
        "WHERE h.user_id = ANY (ARRAY(SELECT DISTINCT user_id FROM told WHERE posting)))",
    .{gather_s},
);

/// The person's alerts that are marked, under a kind still chosen for Discord, and not
/// stale.
const marked_where = std.fmt.comptimePrint(
    "a.posting AND a.made_at >= now() - interval '{d} seconds' AND EXISTS (SELECT 1 FROM alert_choices ch " ++
        "WHERE ch.user_id = a.user_id AND ch.kind = a.kind AND ch.discord)",
    .{stale_s},
);

/// The due time when something is left to post: `gather_s` on, or later if Discord asked.
const again_sql = std.fmt.comptimePrint("greatest(now() + interval '{d} seconds', not_before)", .{gather_s});

/// Clears up to `alert_mail_unmark_max` stale marks, then takes the person whose turn
/// came first, holding them `lease_s`: a head row (0, ID, timezone, marks counted, alerts
/// marked, the newest of them, a test waiting, and the sealed webhook), then the oldest
/// `listed_max` marked alerts (1, ID, character's name, character, about, made, kind,
/// event, NULLs), in that order. No row: nobody's turn has come.
pub const Pick = query.Statement(std.fmt.comptimePrint(
    "WITH stale AS (UPDATE alerts SET posting = false WHERE id = ANY (ARRAY(SELECT id FROM alerts " ++
        "WHERE posting AND made_at < now() - interval '{[stale]d} seconds' ORDER BY made_at LIMIT {[unmark]d}))), " ++
        "who AS (UPDATE alert_hooks h SET due_at = now() + interval '{[lease]d} seconds' FROM users u WHERE u.id = h.user_id " ++
        "AND h.user_id = (SELECT user_id FROM alert_hooks WHERE due_at <= now() ORDER BY due_at, user_id LIMIT 1 FOR UPDATE SKIP LOCKED) " ++
        "RETURNING h.user_id, u.timezone, h.marks, h.testing, h.version, h.key_id, h.nonce, h.tag, h.ciphertext), " ++
        "marked AS (SELECT a.id, a.character_id, a.kind, a.event, a.about_at, a.about_id, a.made_at FROM who JOIN alerts a ON a.user_id = who.user_id " ++
        "WHERE {[where]s}) " ++
        "SELECT 0::int2, w.user_id, w.timezone, w.marks, (SELECT count(*) FROM marked), (SELECT coalesce(max(id), 0) FROM marked), " ++
        "(CASE WHEN w.testing THEN 1 ELSE 0 END)::int2, w.version, w.key_id, w.nonce, w.tag, w.ciphertext FROM who w " ++
        "UNION ALL (SELECT 1::int2, m.id, ch.name, m.character_id, extract(epoch FROM m.about_at)::int8, extract(epoch FROM m.made_at)::int8, " ++
        "m.kind, m.event, NULL, convert_to({[words]s}, 'UTF8'), NULL, NULL FROM marked m JOIN characters ch ON ch.character_id = m.character_id " ++
        "ORDER BY m.id LIMIT {[listed]d}) ORDER BY 1, 2",
    .{ .stale = stale_s, .unmark = constants.alert_mail_unmark_max, .lease = lease_s, .where = marked_where, .listed = listed_max, .words = kinds.wordsSql("m") },
), &.{}, &.{ .int2, .int8, .text, .int8, .int8, .int8, .int2, .int2, .int2, .bytea, .bytea, .bytea });

/// Whether anything is left to post after a write: marks made since the read ($3 is the
/// count read), a test asked for meanwhile, or ($4) alerts kept back by a test post.
const left_sql = "NOT (marks = $3 AND $4 = 0 AND NOT (testing AND $2 > 0))";

/// Person $1's post went: unmarks their alerts up to $2 (0 for a test post, which clears
/// the test), and sets their next turn: none unless something is left (`left_sql`), else
/// `gather_s` on; and no sooner than $6 seconds when Discord's rate limit said to wait.
/// The webhook's row changes only while it holds nonce $5.
pub const Posted = query.Statement(std.fmt.comptimePrint(
    "WITH unmarked AS (UPDATE alerts SET posting = false WHERE user_id = $1 AND posting AND id <= $2) " ++
        "UPDATE alert_hooks SET posted_at = now(), tries = CASE WHEN $2 > 0 THEN 0 ELSE tries END, testing = testing AND $2 > 0, " ++
        "not_before = CASE WHEN $6 > 0 THEN now() + $6 * interval '1 second' END, " ++
        "due_at = CASE WHEN {[left]s} THEN greatest(now() + interval '{[gather]d} seconds', now() + $6 * interval '1 second') END " ++
        "WHERE user_id = $1 AND nonce = $5 RETURNING user_id",
    .{ .left = left_sql, .gather = gather_s },
), &.{ .int8, .int8, .int8, .int2, .bytea, .int8 }, &.{.int8});

/// Person $1's post failed (a server error, an unexpected answer, or none): tried again
/// after each of `retry_s`; after the last, their alerts up to $2 are unmarked unsent (a
/// failed test is dropped) and the next turn is as after a post. Only while the webhook
/// holds nonce $5.
pub const Failed = query.Statement(std.fmt.comptimePrint(
    "WITH h AS (SELECT tries FROM alert_hooks WHERE user_id = $1 AND nonce = $5), " ++
        "unmarked AS (UPDATE alerts SET posting = false WHERE user_id = $1 AND posting AND id <= $2 " ++
        "AND (SELECT tries FROM h) >= {[last]d}) " ++
        "UPDATE alert_hooks SET tries = CASE WHEN tries >= {[last]d} THEN 0 ELSE tries + 1 END, " ++
        "testing = testing AND NOT (tries >= {[last]d} AND $2 = 0), " ++
        "due_at = CASE WHEN tries < {[last]d} THEN greatest(now() + (CASE tries WHEN 0 THEN {[r0]d} WHEN 1 THEN {[r1]d} ELSE {[r2]d} END) " ++
        "* interval '1 second', not_before) WHEN {[left]s} THEN {[again]s} END " ++
        "WHERE user_id = $1 AND nonce = $5 RETURNING user_id",
    .{ .last = retry_s.len, .r0 = retry_s[0], .r1 = retry_s[1], .r2 = retry_s[2], .left = left_sql, .again = again_sql },
), &.{ .int8, .int8, .int8, .int2, .bytea }, &.{.int8});

/// Discord answered 429 for person $1: their next post waits $2 seconds. Only while the
/// webhook holds nonce $3.
pub const Limited = query.Statement(
    "UPDATE alert_hooks SET due_at = now() + $2 * interval '1 second', not_before = now() + $2 * interval '1 second' " ++
        "WHERE user_id = $1 AND nonce = $3 RETURNING user_id",
    &.{ .int8, .int8, .bytea },
    &.{.int8},
);

/// Discord answered 404 or 401 for person $1, or their webhook doesn't open: it is
/// forgotten, their marks cleared, and the page says so. Only while it holds nonce $2.
pub const Gone = query.Statement(
    "WITH gone AS (DELETE FROM alert_hooks WHERE user_id = $1 AND nonce = $2 RETURNING user_id), " ++
        "unmarked AS (UPDATE alerts SET posting = false WHERE user_id = (SELECT user_id FROM gone) AND posting) " ++
        "UPDATE users SET alert_hook_lost_at = now() WHERE id = (SELECT user_id FROM gone) RETURNING id",
    &.{ .int8, .bytea },
    &.{.int8},
);

/// Person $1 has nothing to post: their turn is cleared while their marks are still $2
/// and no test waits, else given one `gather_s` on. Only while the webhook holds nonce $3.
pub const Drop = query.Statement(std.fmt.comptimePrint(
    "UPDATE alert_hooks SET due_at = CASE WHEN marks = $2 AND NOT testing THEN NULL ELSE {s} END " ++
        "WHERE user_id = $1 AND nonce = $3 RETURNING user_id",
    .{again_sql},
), &.{ .int8, .int8, .bytea }, &.{.int8});

/// Person $1's rows didn't decode: they wait `alert_hook_hold_s`.
pub const Hold = query.Statement(std.fmt.comptimePrint(
    "UPDATE alert_hooks SET due_at = now() + interval '{d} seconds' WHERE user_id = $1 RETURNING user_id",
    .{constants.alert_hook_hold_s},
), &.{.int8}, &.{.int8});

pub const set_action = "alert.discord.set";
pub const removed_action = "alert.discord.removed";

/// What a form on the page does with the webhook.
pub const Change = enum(u8) { set = 1, remove = 2, test_post = 3 };

/// Person $1's webhook, by $2 (`Change`): set to the one sealed in $3 to $7, replacing any
/// (its state and marks start afresh, and a lost note is cleared); removed (with its
/// marks); or a test asked for, at most one every `alert_hook_test_gap_s`, due at once
/// unless Discord asked for a wait; the time of the last test is kept with the person, so
/// removing and setting a webhook again never makes room for another. Setting and removing write an audit entry, without
/// the address. Returns how many rows changed: 0 when there was nothing to remove or the
/// test came too soon.
pub const ChangeHook = query.Statement(std.fmt.comptimePrint(
    "WITH set AS (INSERT INTO alert_hooks (user_id, version, key_id, nonce, tag, ciphertext) " ++
        "SELECT $1, $3, $4, $5, $6, $7 WHERE $2 = 1 ON CONFLICT (user_id) DO UPDATE SET version = EXCLUDED.version, " ++
        "key_id = EXCLUDED.key_id, nonce = EXCLUDED.nonce, tag = EXCLUDED.tag, ciphertext = EXCLUDED.ciphertext, set_at = now(), " ++
        "due_at = NULL, not_before = NULL, tries = 0, testing = false, posted_at = NULL RETURNING user_id), " ++
        "removed AS (DELETE FROM alert_hooks WHERE user_id = $1 AND $2 = 2 RETURNING user_id), " ++
        "tested AS (UPDATE alert_hooks SET testing = true, " ++
        "due_at = least(coalesce(due_at, now()), greatest(now(), not_before)) WHERE user_id = $1 AND $2 = 3 " ++
        "AND EXISTS (SELECT 1 FROM users WHERE id = $1 AND (alert_hook_tested_at IS NULL " ++
        "OR alert_hook_tested_at <= now() - interval '{[gap]d} seconds')) RETURNING user_id), " ++
        "tested_at AS (UPDATE users SET alert_hook_tested_at = now() WHERE id = (SELECT user_id FROM tested)), " ++
        "unmarked AS (UPDATE alerts SET posting = false WHERE user_id = $1 AND posting AND $2 <> 3), " ++
        "found AS (UPDATE users SET alert_hook_lost_at = NULL WHERE id = $1 AND $2 <> 3 AND alert_hook_lost_at IS NOT NULL), " ++
        "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT $1, '{[set]s}', $1, '' FROM set UNION ALL SELECT $1, '{[removed]s}', $1, '' FROM removed RETURNING id) " ++
        "SELECT (SELECT count(*) FROM set) + (SELECT count(*) FROM removed) + (SELECT count(*) FROM tested)",
    .{ .gap = constants.alert_hook_test_gap_s, .set = set_action, .removed = removed_action },
), &.{ .int8, .int2, .int2, .int2, .bytea, .bytea, .bytea }, &.{.int8});

/// The parameters of a change: `sealed` only for a set.
pub fn changeParameters(user: u64, change: Change, sealed: ?*const SealedHook) ChangeHook.Parameters {
    assert(user > 0 and user <= std.math.maxInt(i64));
    assert((change == .set) == (sealed != null));
    var parameters: ChangeHook.Parameters = .{ .{ .int8 = @intCast(user) }, .{ .int2 = @backingInt(change) }, null, null, null, null, null };
    if (sealed) |held| {
        parameters[2] = .{ .int2 = held.version };
        parameters[3] = .{ .int2 = held.key_id };
        parameters[4] = .{ .bytea = &held.nonce };
        parameters[5] = .{ .bytea = &held.tag };
        parameters[6] = .{ .bytea = held.ciphertext[0..held.len] };
    }
    assert(parameters[1].?.int2 >= 1 and parameters[1].?.int2 <= 3);
    return parameters;
}

// ---- Rows read back ----------------------------------------------------------------------

pub const RowError = users.Error || account.Error || kinds.Error || store.RowError || query.Error || error{
    /// An ID, count, time, kind or event outside its range, a NULL where a value belongs,
    /// a webhook of the wrong lengths, or a row of neither shape.
    RowInvalid,
};

/// The person `Pick` read.
pub const Person = struct {
    user: u64,
    timezone: account.Timezone,
    /// `marks` as read.
    marks: i64,
    /// Alerts marked, and the newest of them (0 for none).
    marked: u32,
    newest: i64,
    testing: bool,
    webhook: SealedHook,
};

/// The first column of a `Pick` row: 0 for the head, 1 for an alert.
pub fn decodeShape(field: ?[]const u8) RowError!u1 {
    const shape = try intOf(i16, field);
    if (shape != 0 and shape != 1) return error.RowInvalid;
    return @intCast(shape);
}

/// The head row's columns after its first.
pub fn decodePerson(person: *Person, row: *query.Row) RowError!void {
    assert(row.columns == Pick.column_types.len);
    const user = try intOf(i64, try row.field());
    if (user < 1) return error.RowInvalid;
    // Known first, so a row that fails after it still names whose it is.
    person.user = @intCast(user);
    const timezone = try account.decodeTimezone(try row.field());
    const marks = try intOf(i64, try row.field());
    const marked = try intOf(i64, try row.field());
    const newest = try intOf(i64, try row.field());
    if (marks < 0 or marked < 0 or marked > std.math.maxInt(u32) or newest < 0) return error.RowInvalid;
    if ((marked == 0) != (newest == 0)) return error.RowInvalid;
    const testing_flag = try intOf(i16, try row.field());
    if (testing_flag != 0 and testing_flag != 1) return error.RowInvalid;
    var sealed: [5]?[]const u8 = undefined;
    for (&sealed) |*field| field.* = try row.field();
    const webhook = try SealedHook.fromStored(try store.decodeSealed(sealed));
    person.* = .{
        .user = @intCast(user),
        .timezone = timezone,
        .marks = marks,
        .marked = @intCast(marked),
        .newest = newest,
        .testing = testing_flag == 1,
        .webhook = webhook,
    };
    assert(person.user > 0);
}

/// An alert row's columns after its first; `previous` is the ID of the alert before it
/// (0 for the first), and `person` the head read before.
pub fn decodeListed(listed: *mail.Listed, row: *query.Row, previous: i64, person: *const Person) RowError!void {
    assert(row.columns == Pick.column_types.len);
    assert(previous >= 0);
    const id = try intOf(i64, try row.field());
    if (id <= previous or id > person.newest) return error.RowInvalid;
    const name = try users.decodeName(try row.field());
    const character = try intOf(i64, try row.field());
    if (character < 1 or character > route.id_max) return error.RowInvalid;
    const about = try optionalInt(try row.field());
    const made = try intOf(i64, try row.field());
    const kind = try kinds.byId(std.math.cast(u64, try intOf(i16, try row.field())) orelse return error.RowInvalid);
    const event = try intOf(i16, try row.field());
    if (!kinds.eventFits(kind.id, event)) return error.RowInvalid;
    if (try row.field() != null) return error.RowInvalid;
    const planet = try row.field();
    for (0..2) |_| if (try row.field() != null) return error.RowInvalid;
    listed.* = .{
        .id = id,
        .character_id = @intCast(character),
        .name_len = @intCast(name.len),
        .name = undefined,
        .kind = kind.id,
        .event = @fromBackingInt(@intCast(event)),
        .about = about,
        .made = made,
    };
    @memcpy(listed.name[0..name.len], name);
    try mail.decodePlanet(listed, planet);
    assert(listed.nameSlice().len == name.len);
}

/// A write's one row: the person's ID, which must be `user`.
pub fn decodeWritten(field: ?[]const u8, user: u64) RowError!void {
    assert(user > 0);
    const id = try intOf(i64, field);
    if (id != user) return error.RowInvalid;
}

fn intOf(comptime T: type, field: ?[]const u8) RowError!T {
    const bytes = field orelse return error.RowInvalid;
    return query.decodeInt(T, bytes) catch return error.RowInvalid;
}

fn optionalInt(field: ?[]const u8) RowError!?i64 {
    const bytes = field orelse return null;
    return query.decodeInt(i64, bytes) catch return error.RowInvalid;
}

// ---- The post ----------------------------------------------------------------------------

const head_text = "**New alerts on Coalition Connection**, oldest first, times in ";
const head_utc = "UTC";
const head_end = ":\n";
const between = "  ";
const colon = ": ";
const more_text = "And {d} more on the page.\n";
const link_start = "<";
const link_end = "/notifications>";
pub const test_text = "Test post from Coalition Connection: alerts you choose on the notifications page will be posted in this channel.";

/// The room the tail takes at most: how many more, and the link to the page.
const tail_size_max: u32 = more_text.len + 10 + link_start.len + constants.sso_callback_url_size_max + link_end.len;
/// The head at its longest: the timezone's name escaped two bytes to one.
const head_size_max: u32 = head_text.len + 2 * account.timezone_size_max + head_end.len;

comptime {
    assert(head_size_max + tail_size_max < content_max);
    assert(test_text.len < content_max);
}

/// Writes the post's content into `out`: the head, as many of `listed` (oldest first) as
/// fit in `content_max` bytes with the tail, and how many more are on the page. Times are
/// in `zone` (UTC when null).
pub fn writeContent(out: *[content_max]u8, origin: []const u8, person: *const Person, zone: ?*const tz.Zone, listed: []const mail.Listed) []const u8 {
    assert(std.mem.startsWith(u8, origin, "https://") and origin.len <= constants.sso_callback_url_size_max);
    assert(listed.len > 0 and listed.len <= listed_max and listed.len <= person.marked);
    // The head, the longest line and the tail fit: the zone's name escaped to twice its
    // size, and the count of the rest as a u32.
    comptime assert(head_text.len + 2 * account.timezone_size_max + head_end.len + line_size_max +
        fits.longest(more_text, struct { u32 }) + link_start.len + constants.sso_callback_url_size_max + link_end.len <= content_max);
    assert(person.timezone.slice().len <= account.timezone_size_max);
    var writer: std.Io.Writer = .fixed(out);
    writer.writeAll(head_text) catch unreachable;
    if (zone != null) {
        writeEscaped(&writer, person.timezone.slice()) catch unreachable;
    } else writer.writeAll(head_utc) catch unreachable;
    writer.writeAll(head_end) catch unreachable;
    var line: [line_size_max]u8 = undefined;
    var shown: u32 = 0;
    for (listed) |*alert| {
        const text = writeLine(&line, alert, zone);
        if (writer.end + text.len + tail_size_max > content_max) break;
        writer.writeAll(text) catch unreachable;
        shown += 1;
    }
    // The head and the tail always fit with the first line, which is never longer than both.
    assert(shown > 0);
    if (person.marked > shown) writer.print(more_text, .{person.marked - shown}) catch unreachable;
    writer.print(link_start ++ "{s}" ++ link_end, .{origin}) catch unreachable;
    const written = writer.buffered();
    assert(written.len <= content_max);
    return written;
}

/// One alert's line at its longest: a time, the name escaped two bytes to one, and the
/// longest words with their time.
const line_size_max: u32 = tz.minute_text_size + between.len + 2 * users.name_size_max + colon.len + kinds.wordsSize(2 * kinds.about_words_size_max) + 1;

comptime {
    assert(head_size_max + line_size_max + tail_size_max <= content_max);
}

fn writeLine(out: *[line_size_max]u8, alert: *const mail.Listed, zone: ?*const tz.Zone) []const u8 {
    comptime assert(kinds.all.len == 7);
    // A time, the name escaped to twice its size, and the words with the planet's escaped.
    comptime assert(tz.minute_text_size + between.len + 2 * users.name_size_max + colon.len +
        kinds.wordsSize(2 * kinds.about_words_size_max) + 1 <= line_size_max);
    assert(kinds.eventFits(alert.kind, @backingInt(alert.event)));
    var writer: std.Io.Writer = .fixed(out);
    var time: [32]u8 = undefined;
    writer.print("{s}" ++ between, .{tz.minuteText(&time, zone, alert.made)}) catch unreachable;
    writeEscaped(&writer, alert.nameSlice()) catch unreachable;
    writer.writeAll(colon) catch unreachable;
    // The planet's words are the static data's, escaped as a pilot's text is: they can
    // neither mention anyone nor make a link.
    var planet: [2 * kinds.about_words_size_max]u8 = undefined;
    var escaped: std.Io.Writer = .fixed(&planet);
    writeEscaped(&escaped, alert.planetSlice()) catch unreachable;
    const about = if (alert.about) |at| tz.minuteText(&time, zone, at) else null;
    kinds.writeWords(&writer, alert.kind, alert.event, about, escaped.buffered()) catch unreachable;
    writer.writeAll("\n") catch unreachable;
    assert(writer.end <= line_size_max);
    return writer.buffered();
}

/// A pilot's text with Discord's Markdown escaped: a backslash before every ASCII mark,
/// which Discord shows as the mark itself, and a space for any control byte. At most two
/// bytes to one; the caller proves the room.
pub fn writeEscaped(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    assert(text.len <= @max(2 * users.name_size_max, kinds.about_words_size_max));
    const start = writer.end;
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) {
            try writer.writeByte(' ');
        } else if (isMark(byte)) {
            try writer.writeAll(&.{ '\\', byte });
        } else try writer.writeByte(byte);
    }
    assert(writer.end - start <= 2 * text.len);
}

fn isMark(byte: u8) bool {
    return (byte >= '!' and byte <= '/') or (byte >= ':' and byte <= '@') or
        (byte >= '[' and byte <= '`') or (byte >= '{' and byte <= '~');
}

const request_head = "POST /api/webhooks/";
const request_rest = " HTTP/1.1\r\nHost: discord.com\r\n" ++
    "User-Agent: DiscordBot (https://github.com/gewnthar/coalition-connection, 1)\r\n" ++
    "Accept: application/json\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: ";
const body_start = "{\"content\":\"";
/// No mentions at all, and no preview of the link (flag 4, SUPPRESS_EMBEDS).
const body_end = "\",\"allowed_mentions\":{\"parse\":[]},\"flags\":4}";
const request_head_size_max: u32 = request_head.len + stored_size_max + request_rest.len + 10 + 4;

comptime {
    // Control bytes never reach the content (`writeEscaped`), so JSON doubles a byte at
    // most; the bound above allows for \u00XX anyway, and the request still fits.
    assert(request_head_size_max + body_start.len + 2 * content_max + body_end.len <= request_size_max);
}

/// Writes the post of `content` to `webhook` into `out`; returns its length, or null when
/// the content's JSON wouldn't fit (it always does: the content has no control bytes).
pub fn writeRequest(webhook: *const Webhook, content: []const u8, out: *[request_size_max]u8) ?u32 {
    assert(content.len > 0 and content.len <= content_max);
    assert(webhook.len > id_digits_min);
    var body: std.Io.Writer = .fixed(out[request_head_size_max..]);
    body.writeAll(body_start) catch return null;
    writeJson(&body, content) catch return null;
    body.writeAll(body_end) catch return null;
    const body_len: u32 = @intCast(body.end);
    // The head with the longest stored webhook and the body's length as a u32.
    comptime assert(request_head.len + stored_size_max + fits.longest(request_rest ++ "{d}\r\n\r\n", struct { u32 }) <= request_head_size_max);
    assert(webhook.slice().len <= stored_size_max);
    var head: std.Io.Writer = .fixed(out[0..request_head_size_max]);
    head.print(request_head ++ "{s}" ++ request_rest ++ "{d}\r\n\r\n", .{ webhook.slice(), body_len }) catch unreachable;
    const head_len: u32 = @intCast(head.end);
    @memmove(out[head_len..][0..body_len], out[request_head_size_max..][0..body_len]);
    assert(head_len + body_len <= request_size_max);
    return head_len + body_len;
}

fn writeJson(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    assert(text.len > 0 and text.len <= content_max);
    const start = w.end;
    for (text) |byte| switch (byte) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        0...0x09, 0x0b...0x1f => try w.print("\\u{x:0>4}", .{byte}),
        else => try w.writeByte(byte),
    };
    assert(w.end - start >= text.len);
}

// ---- The answer --------------------------------------------------------------------------

pub const Outcome = enum(u8) {
    /// 2xx: the alerts went.
    posted,
    /// 429: wait as long as Discord says.
    limited,
    /// 404 or 401: the webhook is gone; forget it.
    gone,
    /// No answer, a server error, or any other answer: try again later.
    failed,
};

pub const Answer = struct {
    outcome: Outcome,
    /// The HTTP status, or 0 for none: the only part of an answer a log line names.
    status: u16,
    /// Seconds to wait before this webhook's next post, within `wait_min_s` to
    /// `wait_max_s`, or 0 for no wait.
    wait_s: u32,
    /// The 429 is the app's as a whole, not this webhook's: every post waits.
    global: bool,
};

/// The headers an answer is read for.
const Limits = struct {
    remaining: ?u32 = null,
    reset_after: ?u32 = null,
    retry_after: ?u32 = null,
    global: bool = false,
};

/// Reads the pool's result for one post. The reply's chunked body may be decoded in
/// place in `response`.
pub fn classify(result: tls.FetchError!u32, response: []u8) Answer {
    assert(response.len == reply_size_max);
    const failed: Answer = .{ .outcome = .failed, .status = 0, .wait_s = 0, .global = false };
    const len = result catch return failed;
    assert(len <= response.len);
    const limits = readLimits(response[0..len]);
    const answer = reply.parse(response[0..len]) catch return failed;
    const status = answer.status;
    var out: Answer = .{ .outcome = .failed, .status = status, .wait_s = 0, .global = false };
    switch (status) {
        200...299 => {
            out.outcome = .posted;
            if (limits.remaining == 0) out.wait_s = clampWait(limits.reset_after orelse wait_min_s);
        },
        429 => {
            out.outcome = .limited;
            out.global = limits.global;
            // The body's retry_after first, then the headers; a minute when none says.
            const said = bodySeconds(answer.body) orelse limits.retry_after orelse limits.reset_after orelse 60;
            out.wait_s = clampWait(said);
        },
        401, 404 => out.outcome = .gone,
        else => {},
    }
    assert(out.wait_s == 0 or (out.wait_s >= wait_min_s and out.wait_s <= wait_max_s));
    assert(out.outcome != .limited or out.wait_s > 0);
    return out;
}

fn clampWait(seconds: u32) u32 {
    return std.math.clamp(seconds, wait_min_s, wait_max_s);
}

/// Reads the rate-limit headers from a reply's head; a header that doesn't parse counts as
/// absent.
fn readLimits(bytes: []const u8) Limits {
    var limits: Limits = .{};
    assert(bytes.len <= reply_size_max);
    const head_end_at = std.mem.find(u8, bytes, "\r\n\r\n") orelse return limits;
    var lines = std.mem.splitSequence(u8, bytes[0..head_end_at], "\r\n");
    _ = lines.next(); // The status line.
    var count: u32 = 0;
    while (lines.next()) |line| : (count += 1) {
        assert(count < bytes.len);
        const colon_at = std.mem.findScalar(u8, line, ':') orelse continue;
        const name = line[0..colon_at];
        const value = std.mem.trim(u8, line[colon_at + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-remaining")) limits.remaining = parseSeconds(value);
        if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-reset-after")) limits.reset_after = parseSeconds(value);
        if (std.ascii.eqlIgnoreCase(name, "retry-after")) limits.retry_after = parseSeconds(value);
        if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-global") and std.ascii.eqlIgnoreCase(value, "true")) limits.global = true;
        if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-scope") and std.ascii.eqlIgnoreCase(value, "global")) limits.global = true;
    }
    assert(limits.remaining == null or limits.remaining.? <= wait_max_s * 10 + 1);
    return limits;
}

/// The body's "retry_after" number, in whole seconds rounded up.
fn bodySeconds(body: []const u8) ?u32 {
    const key = "\"retry_after\"";
    const at = std.mem.find(u8, body, key) orelse return null;
    const rest = std.mem.trimStart(u8, body[at + key.len ..], " \t\r\n");
    if (rest.len == 0 or rest[0] != ':') return null;
    return parseSeconds(std.mem.trimStart(u8, rest[1..], " \t\r\n"));
}

/// A non-negative decimal number of seconds at the start of `text`, rounded up, and capped
/// past `wait_max_s` so it never overflows. Null when it doesn't start with a digit.
pub fn parseSeconds(text: []const u8) ?u32 {
    if (text.len == 0 or !std.ascii.isDigit(text[0])) return null;
    assert(text.len <= reply_size_max);
    var seconds: u32 = 0;
    var at: usize = 0;
    while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) {
        seconds = @min(seconds * 10 + (text[at] - '0'), wait_max_s * 10);
    }
    if (at < text.len and text[at] == '.') {
        at += 1;
        var fraction = false;
        while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) fraction = fraction or text[at] != '0';
        if (fraction) seconds += 1;
    }
    assert(seconds <= wait_max_s * 10 + 1);
    return seconds;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

fn filled(comptime byte: u8, comptime count: usize) [count]u8 {
    return @splat(byte);
}

test "hook: only Discord's webhook addresses are taken, and only their ID and token" {
    var webhook: Webhook = .{};
    try parseWebhook("https://discord.com/api/webhooks/123456789012345678/abc-DEF_9", &webhook);
    try testing.expectEqualStrings("123456789012345678/abc-DEF_9", webhook.slice());
    try parseWebhook("  https://ptb.discord.com/api/webhooks/12345678901234567/t ", &webhook);
    try testing.expectEqualStrings("12345678901234567/t", webhook.slice());
    try parseWebhook("https://canary.discord.com/api/webhooks/18446744073709551615/" ++ filled('x', 100), &webhook);
    const refused = [_][]const u8{
        "http://discord.com/api/webhooks/123456789012345678/abc",
        "https://discordapp.com/api/webhooks/123456789012345678/abc",
        "https://evil.com/api/webhooks/123456789012345678/abc",
        "https://discord.com.evil.com/api/webhooks/123456789012345678/abc",
        "https://discord.com@evil.com/api/webhooks/123456789012345678/abc",
        "https://discord.com/api/v10/webhooks/123456789012345678/abc",
        "https://discord.com/api/webhooks/1234567890123456/abc",
        "https://discord.com/api/webhooks/123456789012345678901/abc",
        "https://discord.com/api/webhooks/18446744073709551616/abc",
        "https://discord.com/api/webhooks/023456789012345678/abc",
        "https://discord.com/api/webhooks/123456789012345678/",
        "https://discord.com/api/webhooks/123456789012345678",
        "https://discord.com/api/webhooks/123456789012345678/abc/",
        "https://discord.com/api/webhooks/123456789012345678/abc?wait=true",
        "https://discord.com/api/webhooks/123456789012345678/ab%2F",
        "https://discord.com/api/webhooks/123456789012345678/" ++ filled('x', 101),
        "",
    };
    for (refused) |text| {
        try testing.expectError(error.WebhookInvalid, parseWebhook(text, &webhook));
        try testing.expectEqual(@as(u8, 0), webhook.len);
    }
}

const TestRandom = struct {
    prng: std.Random.DefaultPrng = .init(0x400c),

    pub fn randomBytes(self: *TestRandom, buffer: []u8) @import("../io/root.zig").RandomError!void {
        assert(buffer.len > 0);
        self.prng.random().bytes(buffer);
    }
};

test "hook: a webhook seals for its person alone, and opens checked" {
    const keys_file = @import("../tokens/keys.zig");
    var keys: Keys = undefined;
    const file = keys_file.testFile(1, 1);
    try Keys.parse(&file, &keys);
    var random: TestRandom = .{};
    var webhook: Webhook = .{};
    try parseWebhook("https://discord.com/api/webhooks/123456789012345678/tok", &webhook);
    var sealed: seal.Sealed = undefined;
    try sealWebhook(TestRandom, &random, &keys, 5, &webhook, &sealed);
    const held: SealedHook = .fromSealed(&sealed);
    var opened: Webhook = .{};
    try openWebhook(&keys, &held, 5, &opened);
    try testing.expectEqualStrings(webhook.slice(), opened.slice());
    try testing.expectError(error.AuthenticationFailed, openWebhook(&keys, &held, 6, &opened));
    try testing.expectEqual(@as(u8, 0), opened.len);
}

test "hook: names are escaped for Discord's Markdown" {
    var out: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    try writeEscaped(&writer, "**@everyone** _x_ <#1> a\nb");
    try testing.expectEqualStrings("\\*\\*\\@everyone\\*\\* \\_x\\_ \\<\\#1\\> a b", writer.buffered());
    var plain: std.Io.Writer = .fixed(&out);
    try writeEscaped(&plain, "Ann Bee 9");
    try testing.expectEqualStrings("Ann Bee 9", plain.buffered());
}

fn testListed(listed: *mail.Listed, id: i64, name: []const u8, event: mail.Event, about: ?i64) void {
    listed.* = .{ .id = id, .character_id = 90000001, .name_len = @intCast(name.len), .name = undefined, .kind = 1, .event = event, .about = about, .made = 1_800_000_000 };
    @memcpy(listed.name[0..name.len], name);
}

test "hook: the content lists alerts oldest first, within Discord's length, with how many more" {
    var listed: [listed_max]mail.Listed = undefined;
    testListed(&listed[0], 1, "Ann_Bee", .ending, 1_800_003_600);
    testListed(&listed[1], 2, "Bob Sea", .stopped, null);
    var person: Person = .{ .user = 5, .timezone = .{}, .marks = 3, .marked = 2, .newest = 2, .testing = false, .webhook = .{} };
    var out: [content_max]u8 = undefined;
    const utc = writeContent(&out, "https://auth.example.org", &person, null, listed[0..2]);
    try testing.expect(std.mem.startsWith(u8, utc, "**New alerts on Coalition Connection**, oldest first, times in UTC:\n" ++
        "2027-01-15 08:00  Ann\\_Bee: Skill queue ends within a day, at 2027-01-15 09:00\n"));
    try testing.expect(contains(utc, "Bob Sea: Skill queue has stopped\n<https://auth.example.org/notifications>"));
    try testing.expect(!contains(utc, "more on the page"));
    // Twenty of the longest names don't fit: the rest are counted.
    const long: [users.name_size_max]u8 = filled('-', users.name_size_max);
    for (&listed, 1..) |*alert, id| testListed(alert, @intCast(id), &long, .stopped, 1_799_999_000);
    person.marked = 30;
    person.newest = listed_max;
    const full = writeContent(&out, "https://auth.example.org", &person, null, &listed);
    try testing.expect(full.len <= content_max);
    const shown = std.mem.count(u8, full, "Skill queue has stopped");
    try testing.expect(shown > 0 and shown < listed_max);
    var more: [40]u8 = undefined;
    try testing.expect(contains(full, std.fmt.bufPrint(&more, "And {d} more on the page.\n", .{30 - shown}) catch unreachable));
    try testing.expect(std.mem.endsWith(u8, full, "<https://auth.example.org/notifications>"));
}

test "hook: the request posts JSON to discord.com with no mentions" {
    var webhook: Webhook = .{};
    try parseWebhook("https://canary.discord.com/api/webhooks/123456789012345678/tok", &webhook);
    var out: [request_size_max]u8 = undefined;
    const len = writeRequest(&webhook, "a \"b\" \\c\nd", &out).?;
    const text = out[0..len];
    try testing.expect(std.mem.startsWith(u8, text, "POST /api/webhooks/123456789012345678/tok HTTP/1.1\r\nHost: discord.com\r\n"));
    try testing.expect(std.mem.endsWith(u8, text, "\r\n\r\n{\"content\":\"a \\\"b\\\" \\\\c\\nd\",\"allowed_mentions\":{\"parse\":[]},\"flags\":4}"));
    const body_at = std.mem.find(u8, text, "\r\n\r\n").? + 4;
    var length: [32]u8 = undefined;
    try testing.expect(contains(text, std.fmt.bufPrint(&length, "Content-Length: {d}\r\n", .{len - body_at}) catch unreachable));
}

fn answerOf(comptime text: []const u8) Answer {
    var response: [reply_size_max]u8 = undefined;
    @memcpy(response[0..text.len], text);
    return classify(text.len, &response);
}

test "hook: answers are read with Discord's rate limits" {
    const posted = answerOf("HTTP/1.1 204 No Content\r\nX-RateLimit-Remaining: 4\r\nX-RateLimit-Reset-After: 2.5\r\n\r\n");
    try testing.expectEqual(Outcome.posted, posted.outcome);
    try testing.expectEqual(@as(u32, 0), posted.wait_s);
    const last = answerOf("HTTP/1.1 204 No Content\r\nx-ratelimit-remaining: 0\r\nx-ratelimit-reset-after: 2.5\r\n\r\n");
    try testing.expectEqual(@as(u32, 3), last.wait_s);
    const limited = answerOf("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 9\r\nContent-Length: 39\r\n\r\n{\"retry_after\": 64.57, \"global\": false}");
    try testing.expectEqual(Outcome.limited, limited.outcome);
    try testing.expectEqual(@as(u32, 65), limited.wait_s);
    try testing.expect(!limited.global);
    const global = answerOf("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7200\r\nX-RateLimit-Global: true\r\nContent-Length: 0\r\n\r\n");
    try testing.expectEqual(wait_max_s, global.wait_s);
    try testing.expect(global.global);
    const tiny = answerOf("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 0\r\nContent-Length: 0\r\n\r\n");
    try testing.expectEqual(wait_min_s, tiny.wait_s);
    const unsaid = answerOf("HTTP/1.1 429 Too Many Requests\r\nContent-Length: 0\r\n\r\n");
    try testing.expectEqual(@as(u32, 60), unsaid.wait_s);
    try testing.expectEqual(Outcome.gone, answerOf("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n").outcome);
    try testing.expectEqual(Outcome.gone, answerOf("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n").outcome);
    try testing.expectEqual(Outcome.failed, answerOf("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n").outcome);
    try testing.expectEqual(Outcome.failed, answerOf("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n").outcome);
    try testing.expectEqual(Outcome.failed, answerOf("garbage").outcome);
    var response: [reply_size_max]u8 = undefined;
    try testing.expectEqual(Outcome.failed, classify(error.Timeout, &response).outcome);
    try testing.expectEqual(@as(?u32, null), parseSeconds("x1"));
    try testing.expectEqual(@as(?u32, wait_max_s * 10), parseSeconds("99999999999999999999"));
    try testing.expectEqual(@as(?u32, 2), parseSeconds("2.000"));
}

test "hook: the migration and the statements read only what is due, and guard what they write" {
    try testing.expect(contains(schema_sql, "CREATE INDEX alerts_posting ON alerts (user_id, id) WHERE posting;"));
    try testing.expect(contains(schema_sql, "ON alert_hooks (due_at, user_id) WHERE due_at IS NOT NULL;"));
    try testing.expect(contains(mark_due_sql, "coalesce(h.due_at, greatest(now() + interval '300 seconds', h.not_before))"));
    try testing.expect(contains(Pick.text, "WHERE due_at <= now() ORDER BY due_at, user_id LIMIT 1 FOR UPDATE SKIP LOCKED)"));
    try testing.expect(contains(Pick.text, "SET due_at = now() + interval '300 seconds'"));
    try testing.expect(contains(Pick.text, "UNION ALL (SELECT 1::int2, m.id"));
    try testing.expect(contains(Pick.text, "ORDER BY m.id LIMIT 20)"));
    try testing.expect(std.mem.endsWith(u8, Pick.text, ") ORDER BY 1, 2"));
    try testing.expect(contains(Posted.text, "WHERE user_id = $1 AND nonce = $5 RETURNING user_id"));
    try testing.expect(contains(Failed.text, "CASE tries WHEN 0 THEN 60 WHEN 1 THEN 300 ELSE 1800 END"));
    try testing.expect(contains(Failed.text, "AND (SELECT tries FROM h) >= 3)"));
    try testing.expect(contains(Gone.text, "DELETE FROM alert_hooks WHERE user_id = $1 AND nonce = $2"));
    try testing.expect(contains(ChangeHook.text, "alert_hook_tested_at <= now() - interval '60 seconds'"));
    try testing.expect(contains(ChangeHook.text, "'alert.discord.set', $1, ''"));
    const held: SealedHook = .{ .version = 1, .key_id = 2, .len = 20 };
    const set = changeParameters(5, .set, &held);
    try testing.expectEqual(@as(i16, 1), set[1].?.int2);
    try testing.expectEqual(@as(usize, 20), set[6].?.bytea.len);
    const removal = changeParameters(5, .remove, null);
    try testing.expect(removal[2] == null and removal[6] == null);
}

test "hook: a planet's alert names the planet, its words escaped as a pilot's text" {
    var listed: [1]mail.Listed = undefined;
    testListed(&listed[0], 1, "Ann Bee", .stopped, null);
    listed[0].kind = kinds.planet_extractors;
    try mail.decodePlanet(&listed[0], "@everyone, Lava planet");
    var person: Person = .{ .user = 5, .timezone = .{}, .marks = 1, .marked = 1, .newest = 1, .testing = false, .webhook = .{} };
    var out: [content_max]u8 = undefined;
    const content = writeContent(&out, "https://auth.example.org", &person, null, &listed);
    try testing.expect(contains(content, "Ann Bee: An extractor has stopped on \\@everyone\\, Lava planet\n"));
    try testing.expect(!contains(content, " @everyone"));
}
