//! Alerts by email (roadmap core 72, second part): migration 25, and the statements and
//! the text of the email that tells a person about their new alerts.
//!
//! Job:
//!   Migration 25 gives each chosen kind a second choice, `alert_choices.email`; each
//!   alert a mark, `alerts.mailing`, which the judging statement (src/alerts/watch.zig)
//!   sets while the alert's kind is chosen by email, so ticking the box later never mails
//!   older alerts; and each person `alert_mail_due`, when their next email may go,
//!   `alert_mailed_at`, when the last one went, and `alert_marks`, a count of the marks
//!   the judging statement made. Partial indexes hold only marked alerts and only people
//!   with a turn to come.
//!
//!   A person's turn comes `alert_mail_gather_s` after their oldest marked alert, so one
//!   check's alerts go together, and never within `alert_mail_gap_s` of their last alert
//!   email. The sweep (src/alerts/mail_sweep.zig) reads one person whose turn has come
//!   (`Pick`): their timezone, their confirmed address while the Alerts choice on the
//!   account page is on, how many alerts are marked and the newest of them, and the oldest
//!   `alert_mail_listed_max`. It writes and seals the email in the app, and one statement
//!   (`Queue`) queues it through `mail_admit` with the alerts topic, unmarks the alerts up
//!   to the newest one read, and sets the person's next turn: only while the address is
//!   the one read and still confirmed, the Alerts choice is on, and exactly the alerts read
//!   are still marked under a kind still chosen by email. Otherwise it changes nothing and
//!   the next look reads again. So a restart neither loses an alert nor mails it twice.
//!
//!   A person who can't be emailed, or has nothing marked, has their marks cleared
//!   (`Drop`); one `mail_admit` refuses keeps them and waits `alert_mail_gap_s` (`Hold`).
//!   Marks older than `alert_mail_stale_s` are cleared unsent; the alert stays on the page.
//!   The next turn is cleared only while `alert_marks` is the count read, so an alert
//!   marked meanwhile always keeps a turn.
//!
//!   The email is plain text: each alert's time in the person's timezone, the character's
//!   name and what happened, in the page's words, oldest first; how many more are on the
//!   page; a link to it; and the unsubscribe link for alerts.
//!
//! Inputs:
//!   Rows read back (untrusted: each column decoded with a named error).
//!
//! Outputs:
//!   Statement texts, the person and the alerts read, and the email's text.
//!
//! Limits (src/constants.zig): alert_mail_gather_s, alert_mail_gap_s, alert_mail_listed_max,
//! alert_mail_stale_s, alert_mail_unmark_max.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const route = @import("../esi/route.zig");
const store = @import("../tokens/store.zig");
const users = @import("../users/root.zig");
const contact = @import("../users/contact.zig");
const account = @import("../users/account.zig");
const mail_queue = @import("../mail/queue.zig");
const unsubscribe = @import("../mail/unsubscribe.zig");
const tz = @import("../tz/root.zig");
const kinds = @import("kinds.zig");

pub const listed_max: u32 = constants.alert_mail_listed_max;
const gather_s: u32 = constants.alert_mail_gather_s;
const gap_s: u32 = constants.alert_mail_gap_s;
const stale_s: u32 = constants.alert_mail_stale_s;

comptime {
    assert(listed_max > 0 and listed_max <= std.math.maxInt(u8));
    assert(gather_s > 0 and gather_s < gap_s and gap_s <= stale_s);
    assert(constants.alert_mail_unmark_max > 0);
}

/// Migration 25.
pub const schema_sql =
    \\ALTER TABLE alert_choices ADD COLUMN email boolean NOT NULL DEFAULT false;
    \\ALTER TABLE alerts ADD COLUMN mailing boolean NOT NULL DEFAULT false;
    \\CREATE INDEX alerts_mailing ON alerts (user_id, id) WHERE mailing;
    \\CREATE INDEX alerts_mailing_age ON alerts (made_at) WHERE mailing;
    \\ALTER TABLE users ADD COLUMN alert_mail_due timestamptz,
    \\    ADD COLUMN alert_mailed_at timestamptz,
    \\    ADD COLUMN alert_marks int8 NOT NULL DEFAULT 0 CHECK (alert_marks >= 0);
    \\CREATE INDEX users_alert_mail_due ON users (alert_mail_due, id) WHERE alert_mail_due IS NOT NULL
;

/// SQL that is true while person `user`'s kind `kind` is chosen by email: an alert made
/// now is marked.
pub fn emailedSql(comptime user: []const u8, comptime kind: []const u8) []const u8 {
    return comptime "EXISTS (SELECT 1 FROM alert_choices ch WHERE ch.user_id = " ++ user ++ " AND ch.kind = " ++ kind ++ " AND ch.email)";
}

/// A CTE, `mail_due`, for the judging statement: for each person with alerts marked in
/// `told` (columns user_id, mailing), counts the marks and gives them a turn unless they
/// have one: `gather_s` on, and no sooner than `gap_s` after their last alert email.
pub const mark_due_sql = std.fmt.comptimePrint(
    "mail_due AS (UPDATE users u SET alert_marks = u.alert_marks + t.marked, " ++
        "alert_mail_due = coalesce(u.alert_mail_due, greatest(now() + interval '{[gather]d} seconds', " ++
        "u.alert_mailed_at + interval '{[gap]d} seconds')) " ++
        "FROM (SELECT user_id, count(*) AS marked FROM told WHERE mailing GROUP BY user_id) t WHERE u.id = t.user_id)",
    .{ .gather = gather_s, .gap = gap_s },
);

/// `mark_due_sql` for a judge that may tell many alerts at once: each person's row is
/// found through its key, whatever the planner guesses of `told`.
pub const mark_due_keyed_sql = std.fmt.comptimePrint(
    "mail_due AS (UPDATE users u SET alert_marks = u.alert_marks + (SELECT count(*) FROM told t WHERE t.user_id = u.id AND t.mailing), " ++
        "alert_mail_due = coalesce(u.alert_mail_due, greatest(now() + interval '{[gather]d} seconds', " ++
        "u.alert_mailed_at + interval '{[gap]d} seconds')) " ++
        "WHERE u.id = ANY (ARRAY(SELECT DISTINCT user_id FROM told WHERE mailing)))",
    .{ .gather = gather_s, .gap = gap_s },
);

/// The person's alerts that are marked, under a kind still chosen by email, and not stale.
const marked_where = std.fmt.comptimePrint(
    "a.mailing AND a.made_at >= now() - interval '{d} seconds' AND " ++ emailedSql("a.user_id", "a.kind"),
    .{stale_s},
);

/// Clears up to `alert_mail_unmark_max` stale marks, then reads the person whose turn came
/// first: a head row (0, ID, timezone, marks counted, alerts marked, the newest of them,
/// and their address sealed while it is confirmed and the Alerts choice is on, else NULLs),
/// then the oldest `listed_max` marked alerts (1, ID, character's name, character, about,
/// made, kind, event, the planet's words for a planet's alert), in that order. No row: nobody's turn has come.
pub const Pick = query.Statement(std.fmt.comptimePrint(
    "WITH stale AS (UPDATE alerts SET mailing = false WHERE id = ANY (ARRAY(SELECT id FROM alerts " ++
        "WHERE mailing AND made_at < now() - interval '{[stale]d} seconds' ORDER BY made_at LIMIT {[unmark]d}))), " ++
        "who AS (SELECT id, timezone, alert_marks FROM users WHERE alert_mail_due <= now() ORDER BY alert_mail_due, id LIMIT 1), " ++
        "marked AS (SELECT a.id, a.character_id, a.kind, a.event, a.about_at, a.about_id, a.made_at FROM who JOIN alerts a ON a.user_id = who.id " ++
        "WHERE {[where]s}) " ++
        "SELECT 0::int2, w.id, w.timezone, w.alert_marks, (SELECT count(*) FROM marked), (SELECT coalesce(max(id), 0) FROM marked), " ++
        "c.confirmed_version, c.confirmed_key_id, c.confirmed_nonce, c.confirmed_tag, c.confirmed_ciphertext FROM who w " ++
        "LEFT JOIN contact_addresses c ON c.user_id = w.id AND c.alerts AND c.confirmed_version IS NOT NULL " ++
        "UNION ALL (SELECT 1::int2, m.id, ch.name, m.character_id, extract(epoch FROM m.about_at)::int8, extract(epoch FROM m.made_at)::int8, " ++
        "m.kind, m.event, convert_to({[words]s}, 'UTF8'), NULL, NULL FROM marked m JOIN characters ch ON ch.character_id = m.character_id " ++
        "ORDER BY m.id LIMIT {[listed]d}) ORDER BY 1, 2",
    .{ .stale = stale_s, .unmark = constants.alert_mail_unmark_max, .where = marked_where, .listed = listed_max, .words = kinds.wordsSql("m") },
), &.{}, &.{ .int2, .int8, .text, .int8, .int8, .int8, .int2, .int2, .bytea, .bytea, .bytea });

/// Queues person `$1`'s email, sealed in `$3` to `$8` under the site's daily cap `$2`
/// (queue.zig's `insertParameters`), with the alerts topic, through `mail_admit`; unmarks
/// their alerts up to `$9`; sets when it went, and their next turn: none while their marks
/// are still `$11`, else `gap_s` on. Only while their confirmed address is the one read
/// (nonce `$12`), the Alerts choice is on, and `$10` alerts up to `$9` are still marked;
/// otherwise no row, and nothing changed. A refusal of `mail_admit` fails the whole
/// statement. Returns the queued row's ID.
pub const Queue = query.Statement(std.fmt.comptimePrint(
    "WITH ok AS (SELECT u.id FROM users u JOIN contact_addresses c ON c.user_id = u.id WHERE u.id = $1 AND c.alerts " ++
        "AND c.confirmed_version IS NOT NULL AND c.confirmed_nonce = $12 " ++
        "AND (SELECT count(*) FROM alerts a WHERE a.user_id = $1 AND a.id <= $9 AND {[where]s}) = $10), " ++
        "mail_queued AS (INSERT INTO mail_queue (user_id, kind, version, key_id, nonce, tag, ciphertext, topic) " ++
        "SELECT m.who, $3, $4, $5, $6, $7, $8, {[topic]d} FROM ok, mail_admit(ok.id, $2) AS m (who) RETURNING id, user_id), " ++
        "unmarked AS (UPDATE alerts SET mailing = false WHERE user_id = (SELECT user_id FROM mail_queued) AND mailing AND id <= $9), " ++
        "timed AS (UPDATE users u SET alert_mailed_at = now(), alert_mail_due = CASE WHEN u.alert_marks = $11 THEN NULL " ++
        "ELSE now() + interval '{[gap]d} seconds' END FROM mail_queued q WHERE u.id = q.user_id) " ++
        "SELECT id FROM mail_queued",
    .{ .where = marked_where, .topic = @backingInt(unsubscribe.Topic.alerts), .gap = gap_s },
), &(mail_queue.insert_parameter_types ++ [_]query.Type{ .int8, .int8, .int8, .bytea }), &.{.int8});

/// Person `$1` can't be emailed, or has nothing marked: unmarks their alerts up to `$2`,
/// and any whose kind is no longer chosen by email, and clears their turn while their marks
/// are still `$3`, else gives one `gather_s` on. Only while the address an email would go
/// to is still the one read (nonce `$4`, NULL for none); otherwise no row, and nothing
/// changed.
pub const Drop = query.Statement(std.fmt.comptimePrint(
    "WITH still AS (SELECT 1 WHERE (SELECT c.confirmed_nonce FROM contact_addresses c WHERE c.user_id = $1 AND c.alerts " ++
        "AND c.confirmed_version IS NOT NULL) IS NOT DISTINCT FROM $4::bytea), " ++
        "unmarked AS (UPDATE alerts a SET mailing = false WHERE a.user_id = $1 AND a.mailing " ++
        "AND (a.id <= $2 OR NOT {[emailed]s}) AND EXISTS (SELECT 1 FROM still)) " ++
        "UPDATE users SET alert_mail_due = CASE WHEN alert_marks = $3 THEN NULL ELSE now() + interval '{[gather]d} seconds' END " ++
        "WHERE id = $1 AND EXISTS (SELECT 1 FROM still) RETURNING id",
    .{ .emailed = emailedSql("a.user_id", "a.kind"), .gather = gather_s },
), &.{ .int8, .int8, .int8, .bytea }, &.{.int8});

/// `mail_admit` refused person `$1`'s email: their alerts stay marked, for a turn
/// `gap_s` on.
pub const Hold = query.Statement(std.fmt.comptimePrint(
    "UPDATE users SET alert_mail_due = now() + interval '{d} seconds' WHERE id = $1 RETURNING id",
    .{gap_s},
), &.{.int8}, &.{.int8});

pub const RowError = users.Error || account.Error || kinds.Error || store.RowError || contact.RowError || query.Error || error{
    /// An ID, count, time, kind or event outside its range, a NULL where a value belongs,
    /// or a row of neither shape.
    RowInvalid,
};

/// The person `Pick` read.
pub const Person = struct {
    user: u64,
    timezone: account.Timezone,
    /// `alert_marks` as read.
    marks: i64,
    /// Alerts marked, and the newest of them (0 for none).
    marked: u32,
    newest: i64,
    /// Their confirmed address, sealed; null when they can't be emailed.
    address: ?contact.SealedAddress,
};

pub const Event = kinds.Event;

/// One alert `Pick` read.
pub const Listed = struct {
    id: i64,
    character_id: u32,
    name_len: u8,
    name: [users.name_size_max]u8,
    kind: u6,
    event: Event,
    /// UTC seconds: the queue's or extractor's end; null for a queue with none.
    about: ?i64,
    made: i64,
    /// A planet's or a contract's alert: its words (src/alerts/kinds.zig); empty for another
    /// kind.
    planet_len: u16 = 0,
    planet: [kinds.about_words_size_max]u8 = undefined,

    pub fn nameSlice(listed: *const Listed) []const u8 {
        assert(listed.name_len > 0 and listed.name_len <= users.name_size_max);
        assert(listed.id > 0);
        return listed.name[0..listed.name_len];
    }

    pub fn planetSlice(listed: *const Listed) []const u8 {
        assert(listed.planet_len <= kinds.about_words_size_max);
        assert((listed.planet_len > 0) == kinds.hasWords(listed.kind));
        return listed.planet[0..listed.planet_len];
    }
};

/// A planet's words read back: present exactly for a planet's alert, UTF-8, and within
/// their bound; copied into `listed`, whose kind is set.
pub fn decodePlanet(listed: *Listed, field: ?[]const u8) error{RowInvalid}!void {
    assert(listed.kind >= 1);
    listed.planet_len = 0;
    const planet = kinds.hasWords(listed.kind);
    const bytes = field orelse return if (planet) error.RowInvalid else {};
    if (!planet or bytes.len == 0 or bytes.len > 4 * kinds.contract_words_chars_max) return error.RowInvalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.RowInvalid;
    // A contract's words may run longer than a line holds: cut at a character's edge.
    const words = kinds.cutWords(bytes);
    @memcpy(listed.planet[0..words.len], words);
    listed.planet_len = @intCast(words.len);
    assert(listed.planetSlice().len == words.len);
}

/// The first column of a `Pick` row: 0 for the head, 1 for an alert.
pub fn decodeShape(field: ?[]const u8) RowError!u1 {
    const shape = try intOf(i16, field);
    if (shape != 0 and shape != 1) return error.RowInvalid;
    const result: u1 = @intCast(shape);
    assert(result == shape);
    return result;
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
    // None marked has no newest; some marked have one.
    if ((marked == 0) != (newest == 0)) return error.RowInvalid;
    var sealed: [5]?[]const u8 = undefined;
    var nulls: u32 = 0;
    for (&sealed) |*field| {
        field.* = try row.field();
        nulls += @intFromBool(field.* == null);
    }
    const address: ?contact.SealedAddress = switch (nulls) {
        5 => null,
        0 => try contact.SealedAddress.fromStored(try store.decodeSealed(sealed)),
        else => return error.RowInvalid,
    };
    person.* = .{ .user = @intCast(user), .timezone = timezone, .marks = marks, .marked = @intCast(marked), .newest = newest, .address = address };
    assert(person.user > 0);
}

/// An alert row's columns after its first; `previous` is the ID of the alert before it
/// (0 for the first), as they come oldest first, and `person` the head read before.
pub fn decodeListed(listed: *Listed, row: *query.Row, previous: i64, person: *const Person) RowError!void {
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
    try decodePlanet(listed, planet);
    assert(listed.nameSlice().len == name.len);
}

fn intOf(comptime T: type, field: ?[]const u8) RowError!T {
    const bytes = field orelse return error.RowInvalid;
    return query.decodeInt(T, bytes) catch return error.RowInvalid;
}

fn optionalInt(field: ?[]const u8) RowError!?i64 {
    const bytes = field orelse return null;
    return query.decodeInt(i64, bytes) catch return error.RowInvalid;
}

// ---- The email ---------------------------------------------------------------------------

pub const subject = "New alerts on Coalition Connection";
const text_head = "Hello,\n\nYou have new alerts on Coalition Connection (";
const text_order = "), oldest first. ";
const text_zone = "Times are in ";
const text_utc = "Times are in UTC.";
const text_lines = "\n\n";
const text_between = "  ";
const text_colon = ": ";
const text_more = "And {d} more on the page.\n";
const text_link = "\nSee them all, and choose which alerts to get, at:\n";
const text_tail = "\n";
pub const page_path = "/notifications";

/// The longest line: a time, the longest name, and the longest words with their time.
const line_size_max: u32 = tz.minute_text_size + text_between.len + users.name_size_max + text_colon.len + kinds.words_size_max + 1;
/// The longest text before its unsubscribe link.
pub const text_size_max: u32 = text_head.len + constants.sso_callback_url_size_max + text_order.len + text_zone.len +
    account.timezone_size_max + 1 + text_lines.len + listed_max * line_size_max + text_more.len + 10 + text_link.len +
    constants.sso_callback_url_size_max + page_path.len + text_tail.len;
/// The text with its link.
pub const mail_text_size_max: u32 = text_size_max + unsubscribe.footer_size_max;

comptime {
    assert(mail_text_size_max <= constants.mail_text_size_max);
    assert(subject.len <= constants.mail_subject_size_max);
}

/// Writes the email's text, before its unsubscribe link, for `person` and `listed`
/// (oldest first), with times in `zone` (UTC when null), for the site at `origin`.
pub fn writeText(out: *[text_size_max]u8, origin: []const u8, person: *const Person, zone: ?*const tz.Zone, listed: []const Listed) []const u8 {
    assert(std.mem.startsWith(u8, origin, "https://") and origin.len <= constants.sso_callback_url_size_max);
    assert(listed.len > 0 and listed.len <= listed_max and listed.len <= person.marked);
    // Each part at its longest: the origin twice, the zone's name, every line and the count
    // of the rest as a u32.
    comptime assert(text_head.len + 2 * constants.sso_callback_url_size_max + text_order.len + text_zone.len +
        account.timezone_size_max + 1 + text_lines.len + listed_max * line_size_max + fits.longest(text_more, struct { u32 }) +
        text_link.len + page_path.len + text_tail.len <= text_size_max);
    assert(person.timezone.slice().len <= account.timezone_size_max);
    var writer: std.Io.Writer = .fixed(out);
    writer.print(text_head ++ "{s}" ++ text_order, .{origin}) catch unreachable;
    if (zone != null) {
        writer.print(text_zone ++ "{s}.", .{person.timezone.slice()}) catch unreachable;
    } else writer.writeAll(text_utc) catch unreachable;
    writer.writeAll(text_lines) catch unreachable;
    for (listed) |*alert| writeLine(&writer, alert, zone) catch unreachable;
    if (person.marked > listed.len) writer.print(text_more, .{person.marked - listed.len}) catch unreachable;
    writer.print(text_link ++ "{s}" ++ page_path ++ text_tail, .{origin}) catch unreachable;
    const written = writer.buffered();
    assert(std.mem.endsWith(u8, written, page_path ++ text_tail));
    return written;
}

/// One alert's line: when it was made, the character, and what happened.
fn writeLine(writer: *std.Io.Writer, alert: *const Listed, zone: ?*const tz.Zone) std.Io.Writer.Error!void {
    // Every kind `decodeListed` lets through has its words here.
    comptime assert(kinds.all.len == 7);
    assert(kinds.eventFits(alert.kind, @backingInt(alert.event)));
    const start = writer.end;
    var time: [32]u8 = undefined;
    try writer.print("{s}" ++ text_between ++ "{s}" ++ text_colon, .{ tz.minuteText(&time, zone, alert.made), alert.nameSlice() });
    const about = if (alert.about) |at| tz.minuteText(&time, zone, at) else null;
    try kinds.writeWords(writer, alert.kind, alert.event, about, alert.planetSlice());
    try writer.writeAll("\n");
    assert(writer.end - start <= line_size_max);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

test "alert mail: the migration's columns and partial indexes" {
    try testing.expect(contains(schema_sql, "CREATE INDEX alerts_mailing ON alerts (user_id, id) WHERE mailing;"));
    try testing.expect(contains(schema_sql, "CREATE INDEX alerts_mailing_age ON alerts (made_at) WHERE mailing;"));
    try testing.expect(contains(schema_sql, "ON users (alert_mail_due, id) WHERE alert_mail_due IS NOT NULL"));
    try testing.expect(contains(mark_due_sql, "coalesce(u.alert_mail_due, greatest(now() + interval '300 seconds', u.alert_mailed_at + interval '3600 seconds'))"));
}

test "alert mail: the statements read only what is due, and check what was read before queueing" {
    try testing.expect(contains(Pick.text, "WHERE alert_mail_due <= now() ORDER BY alert_mail_due, id LIMIT 1)"));
    try testing.expect(contains(Pick.text, "WHERE mailing AND made_at < now() - interval '86400 seconds' ORDER BY made_at LIMIT 1000"));
    try testing.expect(contains(Pick.text, "ORDER BY m.id LIMIT 20)"));
    // Postgres types a bare 1 as int4, and a UNION takes the wider type: the first column
    // would no longer be the int2 the statement declares.
    try testing.expect(contains(Pick.text, "UNION ALL (SELECT 1::int2, m.id"));
    try testing.expect(contains(Pick.text, "c.alerts AND c.confirmed_version IS NOT NULL"));
    try testing.expect(contains(Queue.text, "c.confirmed_nonce = $12"));
    try testing.expect(contains(Queue.text, "a.id <= $9 AND a.mailing AND a.made_at >= now() - interval '86400 seconds' AND EXISTS"));
    try testing.expect(contains(Queue.text, ") = $10)"));
    try testing.expect(contains(Queue.text, "$8, 2 FROM ok, mail_admit(ok.id, $2)"));
    try testing.expect(contains(Queue.text, "CASE WHEN u.alert_marks = $11 THEN NULL ELSE now() + interval '3600 seconds' END"));
    try testing.expect(contains(Drop.text, "CASE WHEN alert_marks = $3 THEN NULL ELSE now() + interval '300 seconds' END"));
    try testing.expect(contains(Drop.text, "IS NOT DISTINCT FROM $4::bytea"));
    try testing.expect(contains(Drop.text, "(a.id <= $2 OR NOT EXISTS (SELECT 1 FROM alert_choices ch"));
    // Postgres keeps no order across a UNION ALL without one: the head comes first.
    try testing.expect(std.mem.endsWith(u8, Pick.text, ") ORDER BY 1, 2"));
    try testing.expect(contains(Hold.text, "now() + interval '3600 seconds' WHERE id = $1"));
}

fn testField(buffer: []u8, at: *usize, value: ?[]const u8) void {
    const length: i32 = if (value) |bytes| @intCast(bytes.len) else -1;
    std.mem.writeInt(i32, buffer[at.*..][0..4], length, .big);
    at.* += 4;
    if (value) |bytes| {
        @memcpy(buffer[at.*..][0..bytes.len], bytes);
        at.* += bytes.len;
    }
}

fn int(comptime T: type, value: T) [@sizeOf(T)]u8 {
    return std.mem.toBytes(std.mem.nativeToBig(T, value));
}

/// A row whose first column is already taken, as the sweep reads them.
fn testRow(buffer: []u8, fields: []const ?[]const u8) !query.Row {
    var at: usize = 2;
    for (fields) |field| testField(buffer, &at, field);
    std.mem.writeInt(i16, buffer[0..2], @intCast(fields.len), .big);
    var row: query.Row = .{ .reader = .{ .body = buffer[0..at], .position = 2 }, .columns = @intCast(fields.len) };
    _ = try decodeShape(try row.field());
    return row;
}

test "alert mail: rows decode with named errors" {
    var buffer: [512]u8 = undefined;
    var person: Person = undefined;
    const nonce: [24]u8 = @splat(1);
    const tag: [16]u8 = @splat(2);
    var head = try testRow(&buffer, &.{ &int(i16, 0), &int(i64, 5), "Europe/Paris", &int(i64, 3), &int(i64, 2), &int(i64, 9), &int(i16, 1), &int(i16, 0), &nonce, &tag, "abcdefgh" });
    try decodePerson(&person, &head);
    try testing.expectEqual(@as(u64, 5), person.user);
    try testing.expectEqualStrings("Europe/Paris", person.timezone.slice());
    try testing.expect(person.address != null);
    var unmailable = try testRow(&buffer, &.{ &int(i16, 0), &int(i64, 5), null, &int(i64, 3), &int(i64, 2), &int(i64, 9), null, null, null, null, null });
    try decodePerson(&person, &unmailable);
    try testing.expect(person.address == null);
    var partial = try testRow(&buffer, &.{ &int(i16, 0), &int(i64, 5), null, &int(i64, 3), &int(i64, 2), &int(i64, 9), &int(i16, 1), null, null, null, null });
    try testing.expectError(error.RowInvalid, decodePerson(&person, &partial));
    var newest_without = try testRow(&buffer, &.{ &int(i16, 0), &int(i64, 5), null, &int(i64, 3), &int(i64, 0), &int(i64, 9), null, null, null, null, null });
    try testing.expectError(error.RowInvalid, decodePerson(&person, &newest_without));
    var nobody = try testRow(&buffer, &.{ &int(i16, 0), &int(i64, 0), null, &int(i64, 3), &int(i64, 2), &int(i64, 9), null, null, null, null, null });
    try testing.expectError(error.RowInvalid, decodePerson(&person, &nobody));
    var again = try testRow(&buffer, &.{ &int(i16, 0), &int(i64, 5), null, &int(i64, 3), &int(i64, 2), &int(i64, 9), null, null, null, null, null });
    try decodePerson(&person, &again);
    var listed: Listed = undefined;
    var alert = try testRow(&buffer, &.{ &int(i16, 1), &int(i64, 7), "Ann Bee", &int(i64, 90000001), null, &int(i64, 1_800_000_000), &int(i16, 1), &int(i16, 2), null, null, null });
    try decodeListed(&listed, &alert, 0, &person);
    try testing.expectEqualStrings("Ann Bee", listed.nameSlice());
    try testing.expectEqual(Event.stopped, listed.event);
    var out_of_order = try testRow(&buffer, &.{ &int(i16, 1), &int(i64, 7), "Ann Bee", &int(i64, 90000001), null, &int(i64, 1), &int(i16, 1), &int(i16, 2), null, null, null });
    try testing.expectError(error.RowInvalid, decodeListed(&listed, &out_of_order, 7, &person));
    var past_newest = try testRow(&buffer, &.{ &int(i16, 1), &int(i64, 10), "Ann Bee", &int(i64, 90000001), null, &int(i64, 1), &int(i16, 1), &int(i16, 2), null, null, null });
    try testing.expectError(error.RowInvalid, decodeListed(&listed, &past_newest, 0, &person));
    var bad_kind = try testRow(&buffer, &.{ &int(i16, 1), &int(i64, 7), "Ann Bee", &int(i64, 90000001), null, &int(i64, 1), &int(i16, 9), &int(i16, 2), null, null, null });
    try testing.expectError(error.KindUnknown, decodeListed(&listed, &bad_kind, 0, &person));
    var bad_event = try testRow(&buffer, &.{ &int(i16, 1), &int(i64, 7), "Ann Bee", &int(i64, 90000001), null, &int(i64, 1), &int(i16, 1), &int(i16, 3), null, null, null });
    try testing.expectError(error.RowInvalid, decodeListed(&listed, &bad_event, 0, &person));
    var trailing = try testRow(&buffer, &.{ &int(i16, 1), &int(i64, 7), "Ann Bee", &int(i64, 90000001), null, &int(i64, 1), &int(i16, 1), &int(i16, 1), &int(i16, 1), null, null });
    try testing.expectError(error.RowInvalid, decodeListed(&listed, &trailing, 0, &person));
    try testing.expectError(error.RowInvalid, decodeShape(&int(i16, 2)));
}

fn testListed(listed: *Listed, id: i64, name: []const u8, event: Event, about: ?i64) void {
    listed.* = .{ .id = id, .character_id = 90000001, .name_len = @intCast(name.len), .name = undefined, .kind = 1, .event = event, .about = about, .made = 1_800_000_000 };
    @memcpy(listed.name[0..name.len], name);
}

test "alert mail: the text lists alerts oldest first, in the person's timezone, with how many more" {
    var listed: [3]Listed = undefined;
    testListed(&listed[0], 1, "Ann Bee", .ending, 1_800_003_600);
    testListed(&listed[1], 2, "Bob Sea", .stopped, 1_799_999_000);
    testListed(&listed[2], 3, "Cy Dee", .stopped, null);
    var person: Person = .{ .user = 5, .timezone = .{}, .marks = 3, .marked = 3, .newest = 3, .address = null };
    var out: [text_size_max]u8 = undefined;
    const utc = writeText(&out, "https://auth.example.org", &person, null, &listed);
    try testing.expect(contains(utc, "(https://auth.example.org), oldest first. Times are in UTC.\n\n2027-01-15 08:00  Ann Bee: Skill queue ends within a day, at 2027-01-15 09:00\n"));
    try testing.expect(contains(utc, "Bob Sea: Skill queue has stopped (it ended 2027-01-15 07:43)\n"));
    try testing.expect(contains(utc, "Cy Dee: Skill queue has stopped\n\nSee them all"));
    try testing.expect(!contains(utc, "more on the page"));
    try testing.expect(std.mem.endsWith(u8, utc, "https://auth.example.org/notifications\n"));
    person.marked = 25;
    person.timezone = try account.decodeTimezone("Asia/Tokyo");
    var zone: tz.Zone = undefined;
    try tz.load("Asia/Tokyo", &zone);
    const zoned = writeText(&out, "https://auth.example.org", &person, &zone, listed[0..1]);
    try testing.expect(contains(zoned, "Times are in Asia/Tokyo.\n\n2027-01-15 17:00  Ann Bee: Skill queue ends within a day, at 2027-01-15 18:00\n"));
    try testing.expect(contains(zoned, "\nAnd 24 more on the page.\n"));
}

test "alert mail: a planet's alert names the planet, and its words are present exactly for one" {
    var listed: [2]Listed = undefined;
    testListed(&listed[0], 1, "Ann Bee", .ending, 1_800_003_600);
    listed[0].kind = kinds.planet_extractors;
    try decodePlanet(&listed[0], "Jita, Plasma planet");
    testListed(&listed[1], 2, "Bob Sea", .stopped, 1_799_999_000);
    listed[1].kind = kinds.planet_extractors;
    try decodePlanet(&listed[1], "Planet 40000002");
    var person: Person = .{ .user = 5, .timezone = .{}, .marks = 2, .marked = 2, .newest = 2, .address = null };
    var out: [text_size_max]u8 = undefined;
    const text = writeText(&out, "https://auth.example.org", &person, null, &listed);
    try testing.expect(contains(text, "Ann Bee: An extractor stops within 4 hours, at 2027-01-15 09:00 on Jita, Plasma planet\n"));
    try testing.expect(contains(text, "Bob Sea: An extractor has stopped on Planet 40000002 (it ended 2027-01-15 07:43)\n"));
    try testing.expectError(error.RowInvalid, decodePlanet(&listed[0], null));
    try testing.expectError(error.RowInvalid, decodePlanet(&listed[0], ""));
    try testing.expectError(error.RowInvalid, decodePlanet(&listed[0], "\xff"));
    const too_long: [4 * kinds.contract_words_chars_max + 1]u8 = @splat('a');
    try testing.expectError(error.RowInvalid, decodePlanet(&listed[0], &too_long));
    // A contract's words longer than a line holds are cut at a character's edge.
    listed[0].kind = kinds.contracts_own;
    const long = "\u{20ac}" ++ @as([kinds.about_words_size_max]u8, @splat('a'));
    try decodePlanet(&listed[0], long);
    try testing.expectEqual(@as(usize, kinds.about_words_size_max), listed[0].planetSlice().len);
    const cut = @as([kinds.about_words_size_max - 1]u8, @splat('a')) ++ "\u{20ac}";
    try decodePlanet(&listed[0], cut);
    try testing.expectEqual(@as(usize, kinds.about_words_size_max - 1), listed[0].planetSlice().len);
    listed[0].kind = kinds.skill_queues;
    try testing.expectError(error.RowInvalid, decodePlanet(&listed[0], "Jita, Plasma planet"));
    try decodePlanet(&listed[0], null);
}
