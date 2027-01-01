//! Check-in emails (roadmap core 69): leadership asks someone who hasn't been seen whether
//! they are still around.
//!
//! Job:
//!   Own the second half of migration 19: `checkin_admit`, the function that lets one
//!   check-in through, and the leader's daily count it keeps. Read who on a page of the
//!   inactivity list (inactivity.zig) can get a check-in, or whether one person on it can;
//!   then, for each in turn, the caller opens their address and seals the email here
//!   (`sealNext`), and one statement (`Queue`) queues it, through `checkin_admit` and the
//!   mail queue's own `mail_admit`, sets their last check-in, counts it for the leader and
//!   writes the audit entry: who sent it, and to whom, never the address.
//!
//!   The caps are the statement's, so two leaders at once can't both send: one check-in a
//!   person in `checkin_days` days, `leader_daily_max` a UTC day for one leader, none to
//!   someone whose leave hasn't ended, and only to someone who ticked messages from
//!   leadership and has a confirmed address. `checkin_admit` takes a transaction-scoped
//!   advisory lock before it reads anything, and under READ COMMITTED each statement in it
//!   reads a fresh snapshot, so a second check-in waits for the first and then sees it.
//!   Each refusal is its own SQLSTATE, counted on the page that says what happened.
//!
//!   The text is fixed here: the site's name, the pilot's main, how long since they were
//!   seen, links to log in and to set a leave, and the unsubscribe link.
//!
//! Inputs:
//!   The form (`days`, `page`, and `user` for one person); the leader; the moment, UTC
//!   seconds; the backend's answers. Rows read back are untrusted: each column is parsed
//!   with a named error.
//!
//! Outputs:
//!   The candidates, how each check-in went, and the page that says so (`render`).
//!
//! Like the inactivity list, the job is a driver `Exchange` whose context is this struct:
//! it must stay where it is until the driver hands back its end.
//!
//! Limits (src/constants.zig): admin_checkin_days, admin_checkins_daily_max,
//! admin_inactive_rows_max.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("../users/root.zig");
const contact = @import("../users/contact.zig");
const leave = @import("../users/leave.zig");
const seal = @import("../tokens/seal.zig");
const store = @import("../tokens/store.zig");
const Keys = @import("../tokens/keys.zig").Keys;
const message = @import("../mail/message.zig");
const mail_queue = @import("../mail/queue.zig");
const unsubscribe = @import("../mail/unsubscribe.zig");
const html = @import("../html/root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const form = @import("../live/form.zig");
const group_forms = @import("group_forms.zig");
const inactivity = @import("inactivity.zig");
const tz = @import("../tz/root.zig");

pub const checkin_days: u32 = constants.admin_checkin_days;
pub const leader_daily_max: u32 = constants.admin_checkins_daily_max;
pub const rows_max: u32 = inactivity.rows_max;
const seconds_per_day = tz.civil.seconds_per_day;

/// The SQLSTATEs `checkin_admit` raises: the person can't be emailed; their leave hasn't
/// ended; they had a check-in in the last `checkin_days` days; the leader sent
/// `leader_daily_max` today.
pub const cannot_email_sqlstate = "UI001";
pub const on_leave_sqlstate = "UI002";
pub const too_soon_sqlstate = "UI003";
pub const leader_cap_sqlstate = "UI004";

/// The advisory lock `checkin_admit` holds while it counts: a number of this module's own.
const admit_lock: i64 = 0x63686b6e;

comptime {
    assert(checkin_days > 0 and checkin_days == inactivity.checkin_days);
    assert(leader_daily_max > 0 and leader_daily_max <= std.math.maxInt(i16));
    assert(admit_lock != 0x6d61696c); // Not the mail queue's.
}

/// Today, as the leader's count counts days: the UTC date.
const today = "(now() AT TIME ZONE 'UTC')::date";

/// Migration 19's second half: the leader's daily count, and the function that admits one
/// check-in, counts it and sets the person's last check-in.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE users ADD COLUMN checkins_day date,
    \\    ADD COLUMN checkins int2 NOT NULL DEFAULT 0 CHECK (checkins BETWEEN 0 AND {[cap]d});
    \\CREATE FUNCTION checkin_admit(leader int8, who int8) RETURNS int8 LANGUAGE plpgsql AS $admit$
    \\DECLARE
    \\    sent int4;
    \\BEGIN
    \\    IF leader IS NULL OR leader <= 0 OR who IS NULL OR who <= 0 THEN
    \\        RAISE EXCEPTION 'checkin_admit needs a leader and a user' USING ERRCODE = '22023';
    \\    END IF;
    \\    PERFORM pg_advisory_xact_lock({[lock]d});
    \\    IF NOT EXISTS (SELECT 1 FROM contact_addresses WHERE user_id = who AND leadership
    \\        AND confirmed_version IS NOT NULL) THEN
    \\        RAISE EXCEPTION 'user % can''t be emailed by leadership', who USING ERRCODE = '{[email]s}';
    \\    END IF;
    \\    IF EXISTS (SELECT 1 FROM users WHERE id = who AND leave_end > now()) THEN
    \\        RAISE EXCEPTION 'user % is on leave', who USING ERRCODE = '{[leave]s}';
    \\    END IF;
    \\    IF EXISTS (SELECT 1 FROM users WHERE id = who AND last_checkin_at > now() - interval '{[days]d} days') THEN
    \\        RAISE EXCEPTION 'user % had a check-in in the last {[days]d} days', who USING ERRCODE = '{[soon]s}';
    \\    END IF;
    \\    SELECT CASE WHEN checkins_day = {[today]s} THEN checkins ELSE 0 END INTO sent FROM users WHERE id = leader;
    \\    IF sent IS NULL THEN
    \\        RAISE EXCEPTION 'checkin_admit needs a leader who is a user' USING ERRCODE = '22023';
    \\    END IF;
    \\    IF sent >= {[cap]d} THEN
    \\        RAISE EXCEPTION 'user % sent {[cap]d} check-ins today', leader USING ERRCODE = '{[capped]s}';
    \\    END IF;
    \\    UPDATE users SET checkins = sent + 1, checkins_day = {[today]s} WHERE id = leader;
    \\    UPDATE users SET last_checkin_at = now() WHERE id = who;
    \\    RETURN who;
    \\END
    \\$admit$;
, .{
    .cap = leader_daily_max,
    .lock = admit_lock,
    .email = cannot_email_sqlstate,
    .leave = on_leave_sqlstate,
    .days = checkin_days,
    .soon = too_soon_sqlstate,
    .today = today,
    .capped = leader_cap_sqlstate,
});

/// What a check-in form asks for: the page of the list it was on, and one person on it,
/// or everyone on it who can get one (`user` 0).
pub const Form = struct {
    view: inactivity.View,
    user: u64 = 0,
};

pub const FormError = error{FormInvalid};

/// Reads `days=` and `page=`, as the list's query does, and `user=` when there is one.
pub fn parseForm(body: []const u8) FormError!Form {
    assert(body.len <= constants.http_request_size_max);
    const view = inactivity.parseView(body) catch return error.FormInvalid;
    // Both are always posted: a missing one is a form this page never wrote.
    const days = form.value(body, "days") catch return error.FormInvalid;
    const page = form.value(body, "page") catch return error.FormInvalid;
    if (days == null or page == null) return error.FormInvalid;
    var result: Form = .{ .view = view };
    if (form.value(body, "user") catch return error.FormInvalid) |text| {
        result.user = group_forms.idOf(text) catch return error.FormInvalid;
    }
    assert(result.view.page <= inactivity.page_max);
    assert(std.mem.findScalar(u16, &inactivity.days_choices, result.view.days) != null);
    return result;
}

const confirmed_fields = "c.confirmed_version, c.confirmed_key_id, c.confirmed_nonce, c.confirmed_tag, c.confirmed_ciphertext";

/// Who on the page of the list from row `$3`, unseen since before `$1 - $2`, can get a
/// check-in at `$1`, by the rules `checkin_admit` checks again: all of them, or only user
/// `$4` when it isn't 0, with what `$5` counts as seen (inactivity.zig's `Seen`). Each
/// one's ID, main, when last seen (NULL for never), and their confirmed address, sealed;
/// in the list's order.
pub const Candidates = query.Statement(std.fmt.comptimePrint(
    "WITH asked AS (SELECT $4::int8 AS who), {[seen]s}, " ++
        "listed AS (SELECT * FROM seen {[unseen]s} {[order]s} LIMIT {[rows]d} OFFSET $3) " ++
        "SELECT l.id, l.main, extract(epoch FROM l.last)::int8, {[sealed]s} FROM listed l " ++
        "JOIN contact_addresses c ON c.user_id = l.id, asked " ++
        "WHERE c.leadership AND c.confirmed_version IS NOT NULL AND l.leave_end IS NULL " ++
        "AND (l.last_checkin_at IS NULL OR l.last_checkin_at <= to_timestamp($1) - interval '{[days]d} days') " ++
        // By time in game, someone who doesn't share it has no time to be written to about.
        "AND (l.last IS NOT NULL OR $5::int2 = 0) AND (asked.who = 0 OR l.id = asked.who) " ++
        "ORDER BY l.last NULLS FIRST, l.main COLLATE \"C\", l.id",
    .{
        .seen = inactivity.seenSql(5),
        .unseen = inactivity.unseen_sql,
        .order = inactivity.orderSql(5),
        .rows = rows_max,
        .sealed = confirmed_fields,
        .days = checkin_days,
    },
), &.{ .int8, .int8, .int8, .int8, .int2 }, &.{ .int8, .text, .int8, .int2, .int2, .bytea, .bytea, .bytea });

/// One check-in queued for user `$1` by leader `$9`, sealed in `$3` to `$8` under the
/// install's daily cap `$2` (queue.zig's `insertParameters`, then the leader), once
/// `checkin_admit` and `mail_admit` let it, with its topic messages from leadership; and
/// its audit entry. Either refusal fails the whole statement. Returns the queued row's ID.
pub const Queue = query.Statement(std.fmt.comptimePrint(
    "WITH admitted AS (SELECT checkin_admit($9, $1) AS who), " ++
        "mail_queued AS (INSERT INTO mail_queue (user_id, kind, version, key_id, nonce, tag, ciphertext, topic) " ++
        "SELECT m.who, $3, $4, $5, $6, $7, $8, {[topic]d} FROM admitted a, mail_admit(a.who, $2) AS m (who) " ++
        "RETURNING id, user_id), " ++
        "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT $9, '{[action]s}', user_id, '' FROM mail_queued) SELECT id FROM mail_queued",
    .{ .topic = @backingInt(unsubscribe.Topic.leadership), .action = audit_action },
), &(mail_queue.insert_parameter_types ++ [_]query.Type{.int8}), &.{.int8});

/// The audit entry each check-in writes.
pub const audit_action = "admin.inactive.checkin";

/// How one check-in went: sent, or why not. The last three stop the rest: the leader's
/// day is used, the queue is full, or the site's emails for today are used; `interrupted`
/// is a statement or a seal that failed, after which nothing more is tried.
pub const Outcome = enum(u8) {
    sent,
    cannot_email,
    on_leave,
    too_soon,
    person_cap,
    leader_cap,
    queue_full,
    install_cap,
    interrupted,

    /// Whether nothing more can be sent after it.
    pub fn stops(outcome: Outcome) bool {
        const result = switch (outcome) {
            .leader_cap, .queue_full, .install_cap, .interrupted => true,
            .sent, .cannot_email, .on_leave, .too_soon, .person_cap => false,
        };
        // The outcomes that stop the rest come last, after those of one person alone.
        assert(result == (@backingInt(outcome) >= @backingInt(Outcome.leader_cap)));
        assert(!result or outcome != .sent);
        return result;
    }

    /// The outcome a refused `Queue` names by its SQLSTATE; null for any other.
    pub fn ofRefusal(sqlstate: [5]u8) ?Outcome {
        const codes = [_]struct { code: *const [5]u8, outcome: Outcome }{
            .{ .code = cannot_email_sqlstate, .outcome = .cannot_email },
            .{ .code = on_leave_sqlstate, .outcome = .on_leave },
            .{ .code = too_soon_sqlstate, .outcome = .too_soon },
            .{ .code = leader_cap_sqlstate, .outcome = .leader_cap },
        };
        for (codes) |entry| {
            if (std.mem.eql(u8, &sqlstate, entry.code)) {
                assert(entry.outcome != .sent and entry.outcome != .interrupted);
                return entry.outcome;
            }
        }
        const refused = mail_queue.refusal(sqlstate) orelse return null;
        const outcome: ?Outcome = switch (refused) {
            .queue_full => .queue_full,
            .person_cap => .person_cap,
            .install_cap => .install_cap,
            // A statement outside READ COMMITTED is the app's own fault, not the person's.
            .isolation => null,
        };
        assert(outcome == null or outcome.?.stops() or outcome.? == .person_cap);
        return outcome;
    }
};

const outcome_count = std.enums.values(Outcome).len;

pub const Error = users.Error || query.Error || store.RowError || contact.RowError || error{
    /// A time read back that isn't an int8 in the years a leave allows.
    TimeInvalid,
    /// A person that isn't a positive int8, twice, or not the one asked for.
    UserInvalid,
    /// More rows than the statement's LIMIT, or a queued row that isn't one positive ID.
    RowsTooMany,
    /// A queued row's ID that isn't a positive int8, or a check-in that queued none.
    QueuedInvalid,
    /// Postgres refused the statement for a reason no outcome names (its SQLSTATE in
    /// `sqlstate`).
    QueryRefused,
};

/// One person who can get a check-in, as read.
pub const Candidate = struct {
    user: u64,
    name: [users.name_size_max]u8,
    name_len: u8,
    /// When last seen, UTC seconds; null when never.
    seen: ?i64,
    address: contact.SealedAddress,

    pub fn nameSlice(candidate: *const Candidate) []const u8 {
        assert(candidate.name_len > 0);
        assert(candidate.name_len <= users.name_size_max);
        return candidate.name[0..candidate.name_len];
    }
};

pub const Phase = enum(u8) { read, queue };

pub const Job = struct {
    leader: u64,
    now: i64,
    asked: Form,
    /// The install's daily cap, from the config.
    day_cap: u32,
    phase: Phase = .read,
    query: query.Query = undefined,
    candidates: [rows_max]Candidate = undefined,
    count: u32 = 0,
    /// The candidate being queued; those before it are done.
    next: u32 = 0,
    /// The email for candidate `next`, once `sealNext` sealed it.
    sealed: message.Sealed = undefined,
    queued: u32 = 0,
    outcomes: [outcome_count]u32 = @splat(0),
    stopped: ?Outcome = null,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    pub fn init(leader: u64, now: i64, asked: Form, day_cap: u32) Job {
        assert(leader > 0 and leader <= std.math.maxInt(i64));
        assert(now > 0 and now <= leave.time_max);
        assert(day_cap >= 1 and day_cap <= constants.mail_daily_limit);
        return .{ .leader = leader, .now = now, .asked = asked, .day_cap = day_cap };
    }

    /// The read of who can get one. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Job) driver.Exchange {
        assert(self.phase == .read and !self.done);
        assert(self.count == 0 and self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// The statement that queues the sealed email of candidate `next`.
    pub fn queueExchange(self: *Job) driver.Exchange {
        assert(self.phase == .queue and self.next < self.count);
        assert(self.sealed.len > 0 and self.stopped == null);
        self.done = false;
        self.queued = 0;
        self.sqlstate = null;
        self.failure = null;
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// How many check-ins went one way.
    pub fn counted(self: *const Job, outcome: Outcome) u32 {
        assert(self.next <= self.count);
        assert(self.outcomes[@backingInt(outcome)] <= self.count);
        return self.outcomes[@backingInt(outcome)];
    }

    /// Whether every candidate is done with, or nothing more can be sent.
    pub fn finished(self: *const Job) bool {
        assert(self.phase == .queue);
        assert(self.next <= self.count);
        return self.stopped != null or self.next == self.count;
    }

    /// Counts how candidate `next` went, and moves on to the next.
    pub fn record(self: *Job, outcome: Outcome) void {
        assert(self.phase == .queue and self.stopped == null);
        assert(self.next < self.count or outcome == .interrupted);
        self.outcomes[@backingInt(outcome)] += 1;
        self.sealed.len = 0;
        if (outcome.stops()) {
            self.stopped = outcome;
            return;
        }
        self.next += 1;
    }

    /// After the read: the check-ins come next, one at a time.
    pub fn startQueueing(self: *Job) void {
        assert(self.phase == .read and self.done and self.failure == null);
        assert(self.count <= rows_max);
        self.phase = .queue;
        self.sealed.len = 0;
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.failure == null);
        switch (self.phase) {
            .read => {
                const parameters: Candidates.Parameters = .{
                    .{ .int8 = self.now },
                    .{ .int8 = @as(i64, self.asked.view.days) * seconds_per_day },
                    .{ .int8 = @as(i64, self.asked.view.page) * rows_max },
                    .{ .int8 = @intCast(self.asked.user) },
                    .{ .int2 = @backingInt(self.asked.view.seen) },
                };
                self.query = query.startExtended(writer, Candidates, &parameters) catch |err| return self.fail(err);
            },
            .queue => {
                const candidate = &self.candidates[self.next];
                const insert = mail_queue.insertParameters(&.{ .user_id = candidate.user, .kind = .checkin, .day_cap = self.day_cap, .sealed = &self.sealed });
                const parameters: Queue.Parameters = insert ++ [_]?query.Value{.{ .int8 = @intCast(self.leader) }};
                self.query = query.startExtended(writer, Queue, &parameters) catch |err| return self.fail(err);
            },
        }
        assert(self.query.state == .awaiting_parse);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.failure == null);
        assert(self.query.state != .done);
        _ = writer; // One statement: nothing more to send.
        const step = self.query.receive(frame) catch |err| return self.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                const taken = switch (self.phase) {
                    .read => self.takeCandidate(&fields),
                    .queue => self.takeQueued(&fields),
                };
                taken catch |err| return self.fail(err);
                return .pending;
            },
            .done => |outcome| return self.end(outcome),
        }
    }

    /// The statement's end: a refusal an outcome names is counted, not a failure.
    fn end(self: *Job, outcome: query.Outcome) error{ExchangeFailed}!driver.Exchange.Step {
        assert(!self.done);
        assert(self.failure == null);
        if (outcome.sqlstate) |sqlstate| {
            self.sqlstate = sqlstate;
            const known = if (self.phase == .queue) Outcome.ofRefusal(sqlstate) else null;
            if (known) |counted_as| {
                self.done = true;
                self.record(counted_as);
                return .{ .done = outcome.status };
            }
            self.done = true;
            self.failure = error.QueryRefused;
            return .{ .done = outcome.status };
        }
        if (self.phase == .queue) {
            if (self.queued != 1) return self.fail(error.QueuedInvalid);
            self.record(.sent);
        }
        self.done = true;
        return .{ .done = outcome.status };
    }

    fn takeCandidate(self: *Job, fields: *query.Row) Error!void {
        assert(self.phase == .read and !self.done);
        assert(self.count <= rows_max);
        if (self.count == rows_max) return error.RowsTooMany;
        const candidate = &self.candidates[self.count];
        candidate.user = try decodePositive(try fields.field(), error.UserInvalid);
        if (self.asked.user != 0 and candidate.user != self.asked.user) return error.UserInvalid;
        for (self.candidates[0..self.count]) |*before| if (before.user == candidate.user) return error.UserInvalid;
        const name = try users.decodeName(try fields.field());
        candidate.seen = try decodeTime(try fields.field());
        // The statement's own condition, checked again: a person seen since isn't ours.
        if (candidate.seen) |time| if (time > self.now - @as(i64, self.asked.view.days) * seconds_per_day) return error.TimeInvalid;
        var sealed: [5]?[]const u8 = undefined;
        for (&sealed) |*field| field.* = try fields.field();
        candidate.address = try contact.SealedAddress.fromStored(try store.decodeSealed(sealed));
        @memcpy(candidate.name[0..name.len], name);
        candidate.name_len = @intCast(name.len);
        self.count += 1;
        assert(self.count <= rows_max);
    }

    fn takeQueued(self: *Job, fields: *query.Row) Error!void {
        assert(self.phase == .queue and !self.done);
        assert(self.queued <= 1);
        if (self.queued == 1) return error.RowsTooMany;
        _ = try decodePositive(try fields.field(), error.QueuedInvalid);
        self.queued = 1;
    }

    fn fail(self: *Job, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

fn decodePositive(field: ?[]const u8, comptime invalid: Error) Error!u64 {
    comptime assert(invalid != error.QueryRefused);
    const bytes = field orelse return invalid;
    const value = query.decodeInt(i64, bytes) catch return invalid;
    if (value < 1) return invalid;
    return @intCast(value);
}

/// A time as int8 seconds, or null; inside the years a leave allows.
fn decodeTime(field: ?[]const u8) Error!?i64 {
    comptime assert(leave.time_max > 0 and leave.time_max < std.math.maxInt(i64));
    const bytes = field orelse return null;
    const time = query.decodeInt(i64, bytes) catch return error.TimeInvalid;
    if (time < 0 or time > leave.time_max) return error.TimeInvalid;
    return time;
}

// ---- The email ---------------------------------------------------------------------------

pub const subject = "Checking in from Coalition Connection";
const text_head = "Hello,\n\nLeadership on Coalition Connection (";
const text_about = ") is checking in on ";
const text_days = ", last seen there or in the game {d} days ago.";
const text_never = ", not seen there or in the game since this was recorded.";
/// By an hour or two in game: the days since the latest such stretch ended, or since
/// recording began while there is none.
const text_hour = ", with no hour in the game recorded there in the last {d} days.";
const text_two_hours = ", with no two hours in the game recorded there in the last {d} days.";
/// By a FAT: the days since the last fleet a commander counted them in, no longer than
/// `text_two_hours`, which the bound above counts.
const text_fat = ", with no fleet recorded there in the last {d} days.";
const text_login = "\n\nIf you are still around, log in to show it:\n";
/// By a FAT, a login shows nothing: a fleet a commander records does.
const text_fleet = "\n\nIf you are still around, join a fleet that a commander records, or log in:\n";
const text_leave = "\n\nIf you are taking a break, set a leave of absence on your account page, so nobody removes you by mistake:\n";
const text_tail = "\n";
const login_path = "/login";
const account_path = "/account";

/// The longest text before its unsubscribe link: the fixed parts, the origin three times,
/// the main and the days at their longest.
const text_size_max: u32 = text_head.len + 3 * constants.sso_callback_url_size_max + text_about.len + users.name_size_max +
    @max(text_two_hours.len + 20, text_never.len) + @max(text_login.len, text_fleet.len) + login_path.len + text_leave.len + account_path.len + text_tail.len;
/// The text with its link.
pub const mail_text_size_max: u32 = text_size_max + unsubscribe.footer_size_max;

comptime {
    assert(mail_text_size_max <= constants.mail_text_size_max);
    assert(subject.len <= constants.mail_subject_size_max);
}

/// Writes the email's text, before its unsubscribe link, for `candidate` at `now`, for
/// the site at `origin` ("https://host").
pub fn writeText(out: *[text_size_max]u8, origin: []const u8, candidate: *const Candidate, seen: inactivity.Seen, now: i64) []const u8 {
    assert(std.mem.startsWith(u8, origin, "https://"));
    assert(origin.len <= constants.sso_callback_url_size_max);
    // Each part at its longest: the origin three times, the main, and the days as an i64.
    comptime assert(text_head.len + 3 * constants.sso_callback_url_size_max + text_about.len + users.name_size_max +
        @max(fits.longest(text_two_hours, struct { i64 }), text_never.len) + @max(text_login.len, text_fleet.len) + login_path.len + text_leave.len +
        account_path.len + text_tail.len <= text_size_max);
    comptime assert(text_fat.len <= text_two_hours.len);
    var writer: std.Io.Writer = .fixed(out);
    writer.print(text_head ++ "{s}" ++ text_about ++ "{s}", .{ origin, candidate.nameSlice() }) catch unreachable;
    if (candidate.seen) |time| {
        const days = @divFloor(@max(now - time, 0), seconds_per_day);
        switch (seen) {
            .login => writer.print(text_days, .{days}) catch unreachable,
            .hour => writer.print(text_hour, .{days}) catch unreachable,
            .two_hours => writer.print(text_two_hours, .{days}) catch unreachable,
            .fat => writer.print(text_fat, .{days}) catch unreachable,
        }
    } else writer.writeAll(text_never) catch unreachable;
    if (seen == .fat) writer.writeAll(text_fleet) catch unreachable else writer.writeAll(text_login) catch unreachable;
    writer.print("{s}" ++ login_path ++ text_leave ++ "{s}" ++ account_path ++ text_tail, .{ origin, origin }) catch unreachable;
    const written = writer.buffered();
    assert(std.mem.endsWith(u8, written, account_path ++ text_tail));
    return written;
}

/// What the caller holds to seal check-ins: its random source, the keys, the site's origin.
pub fn Sealing(comptime IO: type) type {
    return struct {
        io: *IO,
        keys: *const Keys,
        origin: []const u8,
    };
}

/// Seals the email for the next candidate whose address opens, into `job.sealed`; one
/// whose doesn't is counted as can't be emailed and passed over. Returns whether one is
/// ready to queue. A seal that fails stops the job.
pub fn sealNext(comptime IO: type, sealing: Sealing(IO), job: *Job) bool {
    assert(job.phase == .queue and job.sealed.len == 0);
    assert(job.next <= job.count);
    var address: contact.Address = .{};
    defer address.wipe();
    var text: [text_size_max]u8 = undefined;
    var whole: [mail_text_size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &whole);
    for (0..rows_max) |_| {
        if (job.finished()) return false;
        const candidate = &job.candidates[job.next];
        contact.openAddress(sealing.keys, &candidate.address, candidate.user, &address) catch {
            job.record(.cannot_email);
            continue;
        };
        const body = writeText(&text, sealing.origin, candidate, job.asked.view.seen, job.now);
        // Sized to fit above; were it not to, nothing is sent rather than an email without its link.
        const linked = unsubscribe.withLink(&whole, body, sealing.keys, sealing.origin, candidate.user, .leadership) orelse {
            job.record(.interrupted);
            return false;
        };
        const mail: message.Message = .{ .recipient = address.slice(), .subject = subject, .text = linked };
        message.sealMessage(IO, sealing.io, sealing.keys, .checkin, candidate.user, &mail, &job.sealed) catch {
            job.record(.interrupted);
            return false;
        };
        assert(job.sealed.len > 0);
        return true;
    }
    return false;
}

// ---- The page ----------------------------------------------------------------------------

const page_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Check-ins - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.admin_nav ++
    \\<h1>Check-ins</h1>
    \\
);
const line_start = html.markup("<p>");
const line_end = html.markup("</p>\n");
/// Back to the page of the list the form came from: a GET form with its filter and page.
const back_start = html.markup("<p><form method=\"get\" action=\"" ++ inactivity.list_path ++ "\"><input type=\"hidden\" name=\"days\"");
const back_page = html.markup("><input type=\"hidden\" name=\"page\"");
const back_seen = html.markup("><input type=\"hidden\" name=\"seen\"");
const back_end = html.markup("><button type=\"submit\">Back to the list</button></form></p>\n</body>\n</html>\n");

/// The words for each count, and for what stopped the rest.
const counts = [_]struct { outcome: Outcome, words: []const u8 }{
    .{ .outcome = .sent, .words = "Sent: {d}." },
    .{ .outcome = .cannot_email, .words = "Can't be emailed: {d}." },
    .{ .outcome = .person_cap, .words = "Sent too many emails today already: {d}." },
    .{ .outcome = .on_leave, .words = "On leave: {d}." },
    .{ .outcome = .too_soon, .words = std.fmt.comptimePrint("Sent a check-in in the last {d} days: {{d}}.", .{checkin_days}) },
};

fn stoppedWords(outcome: Outcome) []const u8 {
    assert(outcome.stops());
    comptime assert(leader_daily_max > 1);
    return switch (outcome) {
        .leader_cap => std.fmt.comptimePrint("Stopped: you sent {d} check-ins today, the most a day.", .{leader_daily_max}),
        .queue_full => "Stopped: too many emails are waiting to go. Try again later.",
        .install_cap => "Stopped: the site sent all the emails it may today. Try again tomorrow.",
        .interrupted => "Stopped: the database or the key didn't answer. Try again.",
        .sent, .cannot_email, .on_leave, .too_soon, .person_cap => unreachable,
    };
}

const line_size_max: u32 = 96;
pub const page_size_max: u32 = page_start.trusted_bytes.len + (counts.len + 3) * (line_start.trusted_bytes.len + line_size_max + line_end.trusted_bytes.len) +
    back_start.trusted_bytes.len + back_page.trusted_bytes.len + back_seen.trusted_bytes.len + 3 * (" value=\"\"".len + 10) + back_end.trusted_bytes.len;

comptime {
    for (counts) |entry| assert(std.fmt.count(entry.words, .{rows_max}) <= line_size_max);
    for (std.enums.values(Outcome)) |outcome| if (outcome.stops()) assert(stoppedWords(outcome).len <= line_size_max);
}

/// Writes the page that says how the check-ins went.
pub fn render(buffer: []u8, job: *const Job) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(job.phase == .queue and job.finished());
    var writer: html.Writer = .init(buffer);
    var line: [line_size_max]u8 = undefined;
    try writer.raw(page_start);
    if (job.count == 0) try renderLine(&writer, "Nobody there can get a check-in now.");
    inline for (counts) |entry| {
        const number = job.counted(entry.outcome);
        // Sized at compile time for the most rows a page holds.
        if (number > 0 or entry.outcome == .sent) try renderLine(&writer, fits.print(&line, entry.words, .{number}));
    }
    if (job.stopped) |outcome| {
        try renderLine(&writer, stoppedWords(outcome));
        // The one it stopped at, and every one after it.
        const left = job.count - job.next;
        if (left > 0) try renderLine(&writer, fits.print(&line, "Not sent: {d}.", .{left}));
    }
    try writer.raw(back_start);
    try writer.attribute("value", fits.print(&line, "{d}", .{job.asked.view.days}));
    try writer.raw(back_seen);
    try writer.attribute("value", job.asked.view.seen.word());
    try writer.raw(back_page);
    try writer.attribute("value", fits.print(&line, "{d}", .{job.asked.view.page}));
    try writer.raw(back_end);
    const written = writer.written();
    assert(written.len <= page_size_max);
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

fn renderLine(writer: *html.Writer, words: []const u8) html.render.Error!void {
    assert(words.len > 0 and words.len <= line_size_max);
    assert(writer.context == .text);
    try writer.raw(line_start);
    try writer.text(words);
    try writer.raw(line_end);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const keys_file = @import("../tokens/keys.zig");

test {
    _ = @import("../pg/stand_in_checkin.zig");
}

/// 2026-12-22 12:00:00 UTC.
const test_now: i64 = 1_797_940_800;
const day = seconds_per_day;
const test_origin = "https://auth.example.org";

test "checkin: the form names its page, and one person or none" {
    try testing.expectEqual(Form{ .view = .{ .days = 60, .page = 2 } }, try parseForm("days=60&page=2"));
    try testing.expectEqual(Form{ .view = .{ .days = 14 }, .user = 41 }, try parseForm("user=41&days=14&page=0"));
    const refused = [_][]const u8{ "", "days=30", "page=0", "days=7&page=0", "days=30&page=0&user=0", "days=30&page=0&user=x", "days=30&page=0&user=1&user=2", "days=30&page=01" };
    for (refused) |text| try testing.expectError(error.FormInvalid, parseForm(text));
}

test "checkin: the statements check the rules, and queue with the leadership topic" {
    try testing.expect(std.mem.find(u8, schema_sql, "PERFORM pg_advisory_xact_lock(") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "leave_end > now()") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "last_checkin_at > now() - interval '14 days'") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "IF sent >= 100 THEN") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "CHECK (checkins BETWEEN 0 AND 100)") != null);
    // The read asks the same of each person as the function does.
    const read = Candidates.text;
    try testing.expect(std.mem.find(u8, read, "c.leadership AND c.confirmed_version IS NOT NULL AND l.leave_end IS NULL") != null);
    try testing.expect(std.mem.find(u8, read, "l.last_checkin_at <= to_timestamp($1) - interval '14 days'") != null);
    try testing.expect(std.mem.find(u8, read, comptime inactivity.unseen_sql ++ " " ++ inactivity.orderSql(5) ++ " LIMIT 100 OFFSET $3") != null);
    try testing.expect(std.mem.find(u8, Queue.text, "mail_admit(a.who, $2)") != null);
    try testing.expect(std.mem.find(u8, Queue.text, "$8, 1 FROM admitted") != null);
    try testing.expect(std.mem.find(u8, Queue.text, "SELECT $9, 'admin.inactive.checkin', user_id, '' FROM mail_queued") != null);
}

test "checkin: the stand-in's copies and statement starts agree" {
    const stand_in_checkin = @import("../pg/stand_in_checkin.zig");
    try testing.expectEqual(@as(i64, checkin_days), stand_in_checkin.checkin_days);
    try testing.expectEqual(leader_daily_max, stand_in_checkin.leader_daily_max);
    try testing.expectEqualStrings(audit_action, stand_in_checkin.audit_action);
    const codes = [_]*const [5]u8{ cannot_email_sqlstate, on_leave_sqlstate, too_soon_sqlstate, leader_cap_sqlstate };
    for (codes, stand_in_checkin.refusals) |code, copy| try testing.expectEqualStrings(code, copy);
    try testing.expect(std.mem.startsWith(u8, Candidates.text, "WITH asked AS (SELECT $4::int8 AS who), people AS (SELECT u.id"));
    try testing.expect(std.mem.startsWith(u8, Queue.text, "WITH admitted AS (SELECT checkin_admit($9, $1) AS who), mail_queued AS (INSERT INTO mail_queue"));
}

test "checkin: each refusal is an outcome, and the caps stop the rest" {
    try testing.expectEqual(Outcome.cannot_email, Outcome.ofRefusal("UI001".*).?);
    try testing.expectEqual(Outcome.on_leave, Outcome.ofRefusal("UI002".*).?);
    try testing.expectEqual(Outcome.too_soon, Outcome.ofRefusal("UI003".*).?);
    try testing.expectEqual(Outcome.leader_cap, Outcome.ofRefusal("UI004".*).?);
    try testing.expectEqual(Outcome.queue_full, Outcome.ofRefusal("UM001".*).?);
    try testing.expectEqual(Outcome.person_cap, Outcome.ofRefusal("UM002".*).?);
    try testing.expectEqual(Outcome.install_cap, Outcome.ofRefusal("UM003".*).?);
    try testing.expectEqual(@as(?Outcome, null), Outcome.ofRefusal("UM004".*));
    try testing.expectEqual(@as(?Outcome, null), Outcome.ofRefusal("UC001".*));
    try testing.expect(Outcome.leader_cap.stops() and Outcome.install_cap.stops() and Outcome.queue_full.stops());
    try testing.expect(!Outcome.person_cap.stops() and !Outcome.too_soon.stops() and !Outcome.on_leave.stops());
}

/// Feeds one candidate to `job` as Postgres would send it.
fn feed(job: *Job, user: i64, name: []const u8, seen: ?i64, sealed: *const contact.SealedAddress) Error!void {
    var bytes: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writer.writeInt(i16, 8, .big) catch unreachable;
    writer.writeInt(i32, 8, .big) catch unreachable;
    writer.writeInt(i64, user, .big) catch unreachable;
    writer.writeInt(i32, @intCast(name.len), .big) catch unreachable;
    writer.writeAll(name) catch unreachable;
    if (seen) |time| {
        writer.writeInt(i32, 8, .big) catch unreachable;
        writer.writeInt(i64, time, .big) catch unreachable;
    } else writer.writeInt(i32, -1, .big) catch unreachable;
    for ([_]i16{ sealed.version, sealed.key_id }) |small| {
        writer.writeInt(i32, 2, .big) catch unreachable;
        writer.writeInt(i16, small, .big) catch unreachable;
    }
    for ([_][]const u8{ &sealed.nonce, &sealed.tag, sealed.ciphertext[0..sealed.len] }) |part| {
        writer.writeInt(i32, @intCast(part.len), .big) catch unreachable;
        writer.writeAll(part) catch unreachable;
    }
    var row: query.Row = .{ .reader = .init(writer.buffered()), .columns = 8 };
    _ = try row.reader.int16();
    return job.takeCandidate(&row);
}

fn testKeys(out: *Keys) !void {
    const file = keys_file.testFile(1, 1);
    try Keys.parse(&file, out);
}

fn testAddress(keys: *const Keys, user: u64, text: []const u8) !contact.SealedAddress {
    var random: message.TestRandom = .{};
    var sealed: seal.Sealed = undefined;
    try seal.seal(message.TestRandom, &random, keys, .contact_address, user, text, &sealed);
    return contact.SealedAddress.fromSealed(&sealed);
}

test "checkin: each candidate read back is checked, with a named error" {
    var keys: Keys = undefined;
    try testKeys(&keys);
    const address = try testAddress(&keys, 5, "ann@example.org");
    var job: Job = .init(9, test_now, .{ .view = .{} }, 300);
    try feed(&job, 5, "Ann", null, &address);
    try feed(&job, 6, "Bee", test_now - 31 * day, &address);
    try testing.expectEqual(@as(u32, 2), job.count);
    try testing.expectEqualStrings("Bee", job.candidates[1].nameSlice());
    try testing.expectError(error.UserInvalid, feed(&job, 5, "Ann", null, &address));
    try testing.expectError(error.UserInvalid, feed(&job, 0, "Cee", null, &address));
    try testing.expectError(error.NameInvalid, feed(&job, 7, "", null, &address));
    // Seen within the filter's 30 days.
    try testing.expectError(error.TimeInvalid, feed(&job, 7, "Cee", test_now - 29 * day, &address));
    try testing.expectError(error.TimeInvalid, feed(&job, 7, "Cee", -1, &address));
    var short = address;
    short.len = 2;
    try testing.expectError(error.ContactRowInvalid, feed(&job, 7, "Cee", null, &short));
    try testing.expectEqual(@as(u32, 2), job.count);
    // Only the person asked for.
    var one: Job = .init(9, test_now, .{ .view = .{}, .user = 6 }, 300);
    try testing.expectError(error.UserInvalid, feed(&one, 5, "Ann", null, &address));
    try feed(&one, 6, "Bee", null, &address);
    one.count = rows_max;
    try testing.expectError(error.RowsTooMany, feed(&one, 7, "Cee", null, &address));
}

test "checkin: the email names the main, how long, both links and the way to stop them" {
    var keys: Keys = undefined;
    try testKeys(&keys);
    var job: Job = .init(9, test_now, .{ .view = .{} }, 300);
    try feed(&job, 5, "Ann Bee", test_now - 40 * day - 60, &(try testAddress(&keys, 5, "ann@example.org")));
    // An address sealed for someone else doesn't open for this person.
    try feed(&job, 6, "Cee", null, &(try testAddress(&keys, 5, "cee@example.org")));
    try feed(&job, 7, "Dee", null, &(try testAddress(&keys, 7, "dee@example.org")));
    job.done = true;
    job.startQueueing();
    var random: message.TestRandom = .{};
    const sealing: Sealing(message.TestRandom) = .{ .io = &random, .keys = &keys, .origin = test_origin };
    try testing.expect(sealNext(message.TestRandom, sealing, &job));
    var plain: [message.size_max]u8 = undefined;
    const opened = try message.openMessage(&keys, job.sealed.stored(), .checkin, 5, &plain);
    try testing.expectEqualStrings("ann@example.org", opened.recipient);
    try testing.expectEqualStrings(subject, opened.subject);
    try testing.expect(std.mem.find(u8, opened.text, "(https://auth.example.org) is checking in on Ann Bee, last seen there or in the game 40 days ago.") != null);
    try testing.expect(std.mem.find(u8, opened.text, "log in to show it:\nhttps://auth.example.org/login\n") != null);
    try testing.expect(std.mem.find(u8, opened.text, "by mistake:\nhttps://auth.example.org/account\n") != null);
    try testing.expect(std.mem.find(u8, opened.text, "https://auth.example.org/unsubscribe?u=5&t=leadership&") != null);
    try testing.expect(std.mem.find(u8, opened.text, "ann@example.org") == null);
    job.record(.sent);
    // The second's address doesn't open: counted as can't be emailed, and the third is next.
    try testing.expect(sealNext(message.TestRandom, sealing, &job));
    try testing.expectEqual(@as(u32, 1), job.counted(.cannot_email));
    try testing.expectEqual(@as(u32, 2), job.next);
    const never = try message.openMessage(&keys, job.sealed.stored(), .checkin, 7, &plain);
    try testing.expect(std.mem.find(u8, never.text, "checking in on Dee, not seen there or in the game since this was recorded.") != null);
    job.record(.too_soon);
    try testing.expect(!sealNext(message.TestRandom, sealing, &job));
    try testing.expect(job.finished() and job.stopped == null);
}

test "checkin: a seal that fails stops the rest, and the longest text fits" {
    var keys: Keys = undefined;
    try testKeys(&keys);
    var job: Job = .init(9, test_now, .{ .view = .{} }, 300);
    const name: [users.name_size_max]u8 = @splat('A');
    try feed(&job, 5, &name, 0, &(try testAddress(&keys, 5, "ann@example.org")));
    var text: [text_size_max]u8 = undefined;
    const origin: [constants.sso_callback_url_size_max]u8 = ("https://" ++ @as([constants.sso_callback_url_size_max - 8]u8, @splat('a'))).*;
    try testing.expect(writeText(&text, &origin, &job.candidates[0], .two_hours, leave.time_max).len <= text_size_max);
    // The words follow what counts as seen: seen at 0, so the days since the epoch.
    const days = @divFloor(leave.time_max, 86_400);
    var line: [96]u8 = undefined;
    inline for ([_]struct { inactivity.Seen, []const u8 }{ .{ .login, text_days }, .{ .hour, text_hour }, .{ .two_hours, text_two_hours }, .{ .fat, text_fat } }) |pair| {
        const written = writeText(&text, &origin, &job.candidates[0], pair[0], leave.time_max);
        try testing.expect(std.mem.find(u8, written, try std.fmt.bufPrint(&line, pair[1], .{days})) != null);
        // By a FAT a login shows nothing: the text says what does.
        try testing.expectEqual(pair[0] == .fat, std.mem.find(u8, written, text_fleet) != null);
        try testing.expectEqual(pair[0] != .fat, std.mem.find(u8, written, text_login) != null);
    }
    job.done = true;
    job.startQueueing();
    var random: message.TestRandom = .{ .fail = true };
    try testing.expect(!sealNext(message.TestRandom, .{ .io = &random, .keys = &keys, .origin = test_origin }, &job));
    try testing.expectEqual(@as(?Outcome, .interrupted), job.stopped);
    try testing.expect(job.finished());
}

test "checkin: the page counts each outcome and says what stopped the rest" {
    var job: Job = .init(9, test_now, .{ .view = .{ .days = 60, .page = 2 } }, 300);
    job.count = 6;
    job.done = true;
    job.startQueueing();
    job.sealed.len = 1;
    for ([_]Outcome{ .sent, .sent, .on_leave, .too_soon, .leader_cap }) |outcome| job.record(outcome);
    try testing.expect(job.finished());
    var buffer: [page_size_max]u8 = undefined;
    const page = try render(&buffer, &job);
    try testing.expect(std.mem.find(u8, page, "<p>Sent: 2.</p>\n<p>On leave: 1.</p>\n<p>Sent a check-in in the last 14 days: 1.</p>\n") != null);
    try testing.expect(std.mem.find(u8, page, "<p>Stopped: you sent 100 check-ins today, the most a day.</p>\n<p>Not sent: 2.</p>\n") != null);
    try testing.expect(std.mem.find(u8, page, "Can&#39;t be emailed") == null);
    try testing.expect(std.mem.find(u8, page, "name=\"days\" value=\"60\"><input type=\"hidden\" name=\"seen\" value=\"login\"><input type=\"hidden\" name=\"page\" value=\"2\"><button type=\"submit\">Back to the list</button>") != null);
    var empty: Job = .init(9, test_now, .{ .view = .{} }, 300);
    empty.done = true;
    empty.startQueueing();
    const none = try render(&buffer, &empty);
    try testing.expect(std.mem.find(u8, none, "<p>Nobody there can get a check-in now.</p>\n<p>Sent: 0.</p>\n") != null);
}
