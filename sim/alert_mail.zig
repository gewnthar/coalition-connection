//! Alert email workload for the simulation run: the alert email sweep emailing people
//! their marked alerts while alerts are made, choices change and Postgres fails.
//!
//! The real sweep (src/alerts/mail_sweep.zig) runs its real jobs against a scripted
//! Postgres that holds people, their addresses and choices, their alerts and the mail queue
//! in memory. The scripted server reads the bytes the job wrote, the Parse naming the
//! statement and the Bind its values, and answers as src/alerts/mail.zig's statements do:
//! `Pick` clears stale marks and reads the person whose turn came first; `Queue` queues only
//! while the address is the one read and still confirmed, the Alerts choice is on and
//! exactly the alerts read are marked, refusing for `mail_admit`'s caps; `Drop` and `Hold`
//! as written. Between any two statements the app makes alerts (marked while the kind is
//! chosen by email, giving a turn as the judging statement does), turns choices off and on
//! (off clears the marks, as `SetChoices` does), changes or removes addresses, turns the
//! Alerts choice off and on, and deletes alerts. Jobs fail now and then: refused, or the
//! connection lost before or after a statement took effect; and the process restarts.
//!
//! Checked as the run goes:
//!   - no alert is mailed twice, and none whose kind wasn't chosen by email, or that wasn't
//!     marked, when its email was queued;
//!   - each email opens for its person, as an alert email, to the address they have, and
//!     lists the alerts read, with how many more;
//!   - nobody gets more than the caps allow.
//! At the end, after a calm with no faults and no new alerts, nothing is left marked for
//! anyone, and nobody has a turn to come.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs must
//! match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const driver = cc.pg.driver;
const wire = cc.pg.wire;
const seal = cc.tokens.seal;
const keys_file = cc.tokens.keys;
const Keys = keys_file.Keys;
const message = cc.mail.message;
const mail_queue = cc.mail.queue;
const contact = cc.users.contact;
const mail = cc.alerts.mail;
const sweep_type = cc.alerts.mail_sweep;
const bindValues = cc.pg.stand_in.bindValues;

pub const Error = error{InvariantBroken};

const people_max: u32 = 6;
const alerts_max: u32 = 4096;
const queued_max: u32 = 64;
const ticks_total: u64 = 1200;
const calm_from: u64 = 1000;
const day_cap: u32 = 50;
const tick_s: i64 = 60;
const gather_s: i64 = cc.constants.alert_mail_gather_s;
const gap_s: i64 = cc.constants.alert_mail_gap_s;
const stale_s: i64 = cc.constants.alert_mail_stale_s;
const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

const Random = struct {
    prng: std.Random.DefaultPrng,

    pub fn randomBytes(self: *Random, buffer: []u8) cc.io.RandomError!void {
        assert(buffer.len > 0);
        self.prng.random().bytes(buffer);
    }
};

/// Takes the one job the sweep submits.
const Storage = struct {
    stopping: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(self: *Storage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == sweep_type.job_tag and now > 0);
        assert(self.exchange == null);
        self.exchange = exchange;
    }
};

const Sweep = sweep_type.Sweep(Random);

const Person = struct {
    /// The address, sealed as the app seals it; its number names it in its text.
    sealed: seal.Sealed = undefined,
    address: u32 = 0,
    confirmed: bool = false,
    alerts_on: bool = false,
    email_on: bool = false,
    marks: i64 = 0,
    due: ?i64 = null,
    mailed_at: ?i64 = null,
    /// Emails queued for them today, and the day that counts.
    today: u32 = 0,
};

const Alert = struct {
    id: i64 = 0,
    user: u32 = 0,
    made: i64 = 0,
    live: bool = false,
    mailing: bool = false,
    mailed: bool = false,
    /// Its kind was turned off by email after it was made: it must never be mailed.
    forbidden: bool = false,
};

pub const Counts = struct {
    trace: u64 = fnv_offset,
    jobs: u64 = 0,
    picks: u64 = 0,
    emails: u64 = 0,
    alerts_mailed: u64 = 0,
    changed: u64 = 0,
    capped: u64 = 0,
    site_capped: u64 = 0,
    dropped: u64 = 0,
    stale: u64 = 0,
    made: u64 = 0,
    choices_off: u64 = 0,
    addresses: u64 = 0,
    failures: u64 = 0,
    lost_after: u64 = 0,
    restarts: u64 = 0,
};

const Workload = struct {
    prng: std.Random.DefaultPrng,
    random: Random,
    keys: Keys,
    sweep: Sweep,
    storage: Storage,
    people: [people_max]Person,
    alerts: [alerts_max]Alert,
    alerts_len: u32,
    /// Emails queued and not yet sent, and those sent today, for the site's cap.
    queued: u32,
    sent_today: u32,
    day: i64,
    wall: i64,
    tick: u64,
    counts: Counts,
    wire_buffer: [16 * 1024]u8,
    answer: Answer,

    fn percent(w: *Workload, chance: u32) bool {
        assert(chance <= 100);
        return w.prng.random().uintLessThan(u32, 100) < chance;
    }

    fn fold(w: *Workload, value: u64) void {
        w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
    }
};

/// Backend messages for one statement's answer.
const Answer = struct {
    buffer: [8192]u8 = undefined,
    length: u32 = 0,

    fn message(self: *Answer, kind: u8, body: []const u8) void {
        assert(self.length + 5 + body.len <= self.buffer.len);
        self.buffer[self.length] = kind;
        std.mem.writeInt(i32, self.buffer[self.length + 1 ..][0..4], @intCast(body.len + 4), .big);
        @memcpy(self.buffer[self.length + 5 ..][0..body.len], body);
        self.length += @intCast(5 + body.len);
    }

    /// ParseComplete, BindComplete and a binary RowDescription of `oids`.
    fn head(self: *Answer, oids: []const i32) void {
        assert(oids.len > 0 and oids.len <= 11);
        var body: [2 + 11 * 20]u8 = undefined;
        std.mem.writeInt(i16, body[0..2], @intCast(oids.len), .big);
        var at: u32 = 2;
        for (oids) |oid| {
            @memcpy(body[at..][0..8], "c\x00\x00\x00\x00\x00\x00\x00");
            std.mem.writeInt(i32, body[at + 8 ..][0..4], oid, .big);
            @memcpy(body[at + 12 ..][0..8], "\xff\xff\xff\xff\xff\xff\x00\x01");
            at += 20;
        }
        self.message('1', "");
        self.message('2', "");
        self.message('T', body[0..at]);
    }

    fn row(self: *Answer, values: []const ?[]const u8) void {
        var body: [1024]u8 = undefined;
        std.mem.writeInt(i16, body[0..2], @intCast(values.len), .big);
        var at: u32 = 2;
        for (values) |value| {
            const length: i32 = if (value) |bytes| @intCast(bytes.len) else -1;
            std.mem.writeInt(i32, body[at..][0..4], length, .big);
            at += 4;
            if (value) |bytes| {
                @memcpy(body[at..][0..bytes.len], bytes);
                at += @intCast(bytes.len);
            }
        }
        self.message('D', body[0..at]);
    }

    fn end(self: *Answer) void {
        self.message('C', "SELECT 1\x00");
        self.message('Z', "I");
    }

    fn refuse(self: *Answer, comptime sqlstate: *const [5]u8) void {
        self.message('1', "");
        self.message('2', "");
        self.message('E', "SERROR\x00C" ++ sqlstate ++ "\x00Mrefused\x00\x00");
        self.message('Z', "I");
    }
};

const Statement = enum { pick, queue, drop, hold };

const Written = struct {
    statement: Statement,
    values: [12]?[]const u8,
    count: u32,
};

/// Reads the Parse and the Bind out of the bytes the job wrote.
fn readWritten(bytes: []const u8) Error!Written {
    var written: Written = .{ .statement = .pick, .values = @splat(null), .count = 0 };
    var parsed = false;
    var bound = false;
    var at: usize = 0;
    var messages: u32 = 0;
    while (at < bytes.len and messages < 8) : (messages += 1) {
        if (bytes.len - at < 5) return error.InvariantBroken;
        const length: usize = @intCast(std.mem.readInt(i32, bytes[at + 1 ..][0..4], .big));
        if (length < 4 or at + 1 + length > bytes.len) return error.InvariantBroken;
        const body = bytes[at + 5 .. at + 1 + length];
        switch (bytes[at]) {
            'P' => {
                const sql = body[(std.mem.findScalar(u8, body, 0) orelse return error.InvariantBroken) + 1 ..];
                written.statement = if (std.mem.startsWith(u8, sql, mail.Pick.text[0..40])) .pick else if (std.mem.startsWith(u8, sql, mail.Queue.text[0..40]))
                    .queue
                else if (std.mem.startsWith(u8, sql, mail.Drop.text[0..40])) .drop else if (std.mem.startsWith(u8, sql, mail.Hold.text[0..40])) .hold else return error.InvariantBroken;
                parsed = true;
            },
            'B' => {
                written.count = bindValues(body, &written.values) catch return error.InvariantBroken;
                bound = true;
            },
            else => {},
        }
        at += 1 + length;
    }
    if (!parsed or !bound) return error.InvariantBroken;
    return written;
}

fn int(comptime T: type, bytes: ?[]const u8) Error!T {
    const value = bytes orelse return error.InvariantBroken;
    if (value.len != @sizeOf(T)) return error.InvariantBroken;
    return std.mem.readInt(T, value[0..@sizeOf(T)], .big);
}

fn be(comptime T: type, value: T) [@sizeOf(T)]u8 {
    return std.mem.toBytes(std.mem.nativeToBig(T, value));
}

/// Whether alert `alert` counts as marked now, as the statements' condition says.
fn marked(w: *const Workload, alert: *const Alert) bool {
    return alert.live and alert.mailing and alert.made >= w.wall - stale_s and w.people[alert.user].email_on;
}

/// `Pick`: clears stale marks, up to the statement's limit, then the person whose turn came
/// first, and their alerts.
fn answerPick(w: *Workload) Error!void {
    var cleared: u32 = 0;
    for (w.alerts[0..w.alerts_len]) |*alert| {
        if (cleared == cc.constants.alert_mail_unmark_max) break;
        if (alert.live and alert.mailing and alert.made < w.wall - stale_s) {
            cleared += 1;
            alert.mailing = false;
            w.counts.stale += 1;
        }
    }
    w.answer.head(&.{ 21, 20, 25, 20, 20, 20, 21, 21, 17, 17, 17 });
    var who: ?u32 = null;
    for (&w.people, 0..) |*person, at| {
        const due = person.due orelse continue;
        if (due > w.wall) continue;
        if (who == null or due < w.people[who.?].due.?) who = @intCast(at);
    }
    const user = who orelse return w.answer.end();
    w.counts.picks += 1;
    try headRow(w, user);
    var listed: u32 = 0;
    for (w.alerts[0..w.alerts_len]) |*alert| {
        if (alert.user != user or !marked(w, alert) or listed == mail.listed_max) continue;
        listed += 1;
        var name: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&name, "Pilot {d}", .{alert.id}) catch unreachable;
        w.answer.row(&.{ &be(i16, 1), &be(i64, alert.id), text, &be(i64, 90000001), null, &be(i64, alert.made), &be(i16, 1), &be(i16, 2), null, null, null });
    }
    w.answer.end();
    w.fold(user);
}

fn headRow(w: *Workload, user: u32) Error!void {
    const person = &w.people[user];
    var count: i64 = 0;
    var newest: i64 = 0;
    for (w.alerts[0..w.alerts_len]) |*alert| {
        if (alert.user != user or !marked(w, alert)) continue;
        count += 1;
        newest = alert.id;
    }
    const sealed = &person.sealed;
    const reachable = person.confirmed and person.alerts_on;
    const version = be(i16, seal.version);
    const key = be(i16, sealed.key_id);
    w.answer.row(&.{
        &be(i16, 0),                          &be(i64, user + 1),                                if (user % 2 == 0) "Europe/Paris" else null,
        &be(i64, person.marks),               &be(i64, count),                                   &be(i64, newest),
        if (reachable) &version else null,    if (reachable) &key else null,                     if (reachable) &sealed.nonce else null,
        if (reachable) &sealed.tag else null, if (reachable) sealed.ciphertextSlice() else null,
    });
}

/// `Queue`: only while what was read still holds, and under the caps.
fn answerQueue(w: *Workload, written: *const Written) Error!void {
    if (written.count != 12) return error.InvariantBroken;
    const user = try userOf(written.values[0]);
    const person = &w.people[user];
    const newest = try int(i64, written.values[8]);
    const count = try int(i64, written.values[9]);
    const marks = try int(i64, written.values[10]);
    const nonce = written.values[11] orelse return error.InvariantBroken;
    if (try int(i16, written.values[2]) != @backingInt(message.Kind.alerts)) return error.InvariantBroken;
    if (try int(i32, written.values[1]) != day_cap) return error.InvariantBroken;
    var now_marked: i64 = 0;
    for (w.alerts[0..w.alerts_len]) |*alert| now_marked += @intFromBool(alert.user == user and alert.id <= newest and marked(w, alert));
    const holds = person.confirmed and person.alerts_on and std.mem.eql(u8, nonce, &person.sealed.nonce) and now_marked == count;
    if (!holds) {
        w.counts.changed += 1;
        w.answer.head(&.{20});
        return w.answer.end();
    }
    if (w.queued >= queued_max) return w.answer.refuse(mail_queue.full_sqlstate);
    if (w.sent_today + w.queued >= day_cap) {
        w.counts.site_capped += 1;
        return w.answer.refuse(mail_queue.install_cap_sqlstate);
    }
    if (person.today >= cc.constants.mail_per_user_daily_max) {
        w.counts.capped += 1;
        return w.answer.refuse(mail_queue.person_cap_sqlstate);
    }
    // Never within the gap of the last alert email.
    if (person.mailed_at) |last| if (w.wall < last + gap_s) return error.InvariantBroken;
    try checkEmail(w, written, user, count);
    person.today += 1;
    w.queued += 1;
    w.counts.emails += 1;
    for (w.alerts[0..w.alerts_len]) |*alert| {
        if (alert.user != user or !alert.live or !alert.mailing or alert.id > newest) continue;
        const listed = marked(w, alert);
        alert.mailing = false;
        // A stale mark goes unsent; any other was in this email.
        if (!listed) continue;
        // Never twice, and never one whose kind was turned off by email since it was made.
        if (alert.mailed or alert.forbidden or !person.email_on) return error.InvariantBroken;
        alert.mailed = true;
        w.counts.alerts_mailed += 1;
    }
    person.mailed_at = w.wall;
    person.due = if (person.marks == marks) null else w.wall + gap_s;
    w.answer.head(&.{20});
    w.answer.row(&.{&be(i64, @intCast(w.counts.emails))});
    w.answer.end();
    w.fold(@intCast(w.counts.emails));
}

/// The email opens for its person, as an alert email, to their address, listing what was read.
fn checkEmail(w: *Workload, written: *const Written, user: u32, count: i64) Error!void {
    const stored: seal.Stored = .{
        .version = @intCast(try int(i16, written.values[3])),
        .key_id = @intCast(try int(i16, written.values[4])),
        .nonce = written.values[5] orelse return error.InvariantBroken,
        .tag = written.values[6] orelse return error.InvariantBroken,
        .ciphertext = written.values[7] orelse return error.InvariantBroken,
    };
    var plain: [message.size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &plain);
    const opened = message.openMessage(&w.keys, stored, .alerts, user + 1, &plain) catch return error.InvariantBroken;
    var expected: [64]u8 = undefined;
    const address = std.fmt.bufPrint(&expected, "pilot{d}.{d}@example.org", .{ user, w.people[user].address }) catch unreachable;
    if (!std.mem.eql(u8, opened.recipient, address)) return error.InvariantBroken;
    const lines = std.mem.count(u8, opened.text, ": Skill queue has stopped\n");
    if (lines != @min(count, mail.listed_max)) return error.InvariantBroken;
    var more: [48]u8 = undefined;
    const more_text = std.fmt.bufPrint(&more, "And {d} more on the page.", .{count - @as(i64, @intCast(lines))}) catch unreachable;
    if ((count > mail.listed_max) != (std.mem.find(u8, opened.text, more_text) != null)) return error.InvariantBroken;
}

fn userOf(bytes: ?[]const u8) Error!u32 {
    const id = try int(i64, bytes);
    if (id < 1 or id > people_max) return error.InvariantBroken;
    return @intCast(id - 1);
}

/// `Drop` and `Hold`, as written.
fn answerWrite(w: *Workload, written: *const Written) Error!void {
    const user = try userOf(written.values[0]);
    const person = &w.people[user];
    if (written.statement == .hold) {
        if (written.count != 1) return error.InvariantBroken;
        person.due = w.wall + gap_s;
    } else {
        if (written.count != 4) return error.InvariantBroken;
        // Only while the address an email would go to is the one read.
        const reachable = person.confirmed and person.alerts_on;
        const read = written.values[3];
        const still = if (read) |nonce| reachable and std.mem.eql(u8, nonce, &person.sealed.nonce) else !reachable;
        if (!still) {
            w.counts.changed += 1;
            w.answer.head(&.{20});
            return w.answer.end();
        }
        const newest = try int(i64, written.values[1]);
        for (w.alerts[0..w.alerts_len]) |*alert| {
            if (alert.user == user and alert.mailing and (alert.id <= newest or !person.email_on)) alert.mailing = false;
        }
        person.due = if (person.marks == try int(i64, written.values[2])) null else w.wall + gather_s;
        w.counts.dropped += 1;
    }
    w.answer.head(&.{20});
    w.answer.row(&.{&be(i64, user + 1)});
    w.answer.end();
    w.fold(user + 0x100);
}

/// The app between statements, for a person drawn at random: `act` for them.
fn actAny(w: *Workload) void {
    act(w, w.prng.random().uintLessThan(u32, people_max));
}

/// The one person whose choices never change and who gets the most alerts: enough emails
/// to reach the daily cap.
const busy_user: u32 = 3;

/// The app between statements: alerts made, choices and addresses changed, alerts gone,
/// and now and then everything put back on, so most people can be emailed most of the time.
fn act(w: *Workload, user: u32) void {
    assert(user < people_max);
    const person = &w.people[user];
    const roll = w.prng.random().uintLessThan(u32, 100);
    switch (if (user == busy_user) roll % 55 else roll) {
        0...54 => if (w.tick < calm_from and w.alerts_len + 1 < alerts_max) {
            // The judging statement: marked while chosen by email, and a turn.
            w.alerts[w.alerts_len] = .{ .id = w.alerts_len + 1, .user = user, .made = w.wall, .live = true, .mailing = person.email_on };
            if (w.percent(30)) {
                const busy = &w.people[busy_user];
                w.alerts_len += 1;
                w.alerts[w.alerts_len] = .{ .id = w.alerts_len + 1, .user = busy_user, .made = w.wall, .live = true, .mailing = true };
                busy.marks += 1;
                if (busy.due == null) busy.due = @max(w.wall + gather_s, (busy.mailed_at orelse w.wall) + gap_s);
            }
            w.alerts_len += 1;
            w.counts.made += 1;
            if (person.email_on) {
                person.marks += 1;
                if (person.due == null) person.due = @max(w.wall + gather_s, (person.mailed_at orelse w.wall) + gap_s);
            }
        },
        55...59 => {
            person.email_on = !person.email_on;
            if (!person.email_on) {
                w.counts.choices_off += 1;
                for (w.alerts[0..w.alerts_len]) |*alert| {
                    if (alert.user != user) continue;
                    alert.mailing = false;
                    alert.forbidden = true;
                }
            }
        },
        60...66 => giveAddress(w, user),
        // Only an address can be confirmed: someone who never gave one stays unconfirmed.
        67...69 => person.confirmed = person.address > 0 and !person.confirmed,
        70...72 => person.alerts_on = !person.alerts_on,
        73...79 => if (w.alerts_len > 0) {
            w.alerts[w.prng.random().uintLessThan(u32, w.alerts_len)].live = false;
        },
        80...99 => {
            person.confirmed = person.address > 0;
            person.alerts_on = true;
            person.email_on = true;
        },
        else => unreachable,
    }
    w.fold(user);
}

/// A new confirmed address for `user`, sealed under the key as the app seals it.
fn giveAddress(w: *Workload, user: u32) void {
    const person = &w.people[user];
    person.address += 1;
    var text: [64]u8 = undefined;
    const address = std.fmt.bufPrint(&text, "pilot{d}.{d}@example.org", .{ user, person.address }) catch unreachable;
    seal.seal(Random, &w.random, &w.keys, .contact_address, user + 1, address, &person.sealed) catch unreachable;
    person.confirmed = true;
    w.counts.addresses += 1;
}

/// Runs the job the sweep submitted, statement by statement, with the app acting and,
/// before the calm, a failure now and then between them.
fn runJob(w: *Workload, now: u64) Error!void {
    const exchange = w.storage.exchange.?;
    w.storage.exchange = null;
    w.counts.jobs += 1;
    var writer: wire.Writer = .init(&w.wire_buffer);
    exchange.start(exchange.context, &writer) catch return error.InvariantBroken;
    var statements: u32 = 0;
    while (statements < 3 * sweep_type.people_max + 1) : (statements += 1) {
        const faulty = w.tick < calm_from;
        if (faulty and w.percent(4)) return lose(w, now);
        // Often the person the job is on: what it read changes under it.
        if (faulty and w.percent(30)) {
            if (w.sweep.headed and w.percent(60)) act(w, @intCast(w.sweep.person.user - 1)) else actAny(w);
        }
        const written = try readWritten(writer.written());
        w.answer.length = 0;
        if (faulty and w.percent(2)) {
            w.answer.refuse("57014");
        } else switch (written.statement) {
            .pick => try answerPick(w),
            .queue => try answerQueue(w, &written),
            .drop, .hold => try answerWrite(w, &written),
        }
        // The answer lost after the statement took effect, now and then with a restart.
        if (faulty and w.percent(3)) {
            w.counts.lost_after += 1;
            lose(w, now);
            if (w.percent(50)) restart(w, now);
            return;
        }
        writer = .init(&w.wire_buffer);
        const last = try feed(w, exchange, &writer) orelse {
            w.counts.failures += 1;
            w.sweep.onDone(.{ .tag = sweep_type.job_tag, .result = error.ExchangeFailed }, now);
            return;
        };
        if (last == .done) {
            w.sweep.onDone(.{ .tag = sweep_type.job_tag, .result = {} }, now);
            return;
        }
    }
    return error.InvariantBroken;
}

/// A new process: its sweep starts afresh.
fn restart(w: *Workload, now: u64) void {
    assert(w.sweep.state != .running);
    w.sweep.init(&w.random, &w.keys, "https://auth.example.org", day_cap, now);
    w.storage = .{};
    w.counts.restarts += 1;
}

fn lose(w: *Workload, now: u64) void {
    assert(w.sweep.state == .running);
    w.counts.failures += 1;
    w.sweep.onDone(.{ .tag = sweep_type.job_tag, .result = error.ConnectionUnavailable }, now);
}

/// Hands the answer to the job; null when the job failed on it.
fn feed(w: *Workload, exchange: driver.Exchange, writer: *wire.Writer) Error!?driver.Exchange.Step {
    var position: u32 = 0;
    var last: driver.Exchange.Step = .pending;
    var frames: u32 = 0;
    while (position < w.answer.length and frames < 64) : (frames += 1) {
        const frame = wire.decodeFrame(w.answer.buffer[position..w.answer.length]) catch return error.InvariantBroken;
        position += @intCast(frame.consumed);
        last = exchange.receive(exchange.context, frame, writer) catch return null;
    }
    if (position != w.answer.length) return error.InvariantBroken;
    return last;
}

fn step(w: *Workload) Error!void {
    w.tick += 1;
    w.wall += tick_s;
    const now = w.tick * @as(u64, @intCast(tick_s)) * std.time.ns_per_s;
    // A new day: the daily counts start over, and the mail sender has sent what was queued.
    if (@divFloor(w.wall, 86_400) != w.day) {
        w.day = @divFloor(w.wall, 86_400);
        for (&w.people) |*person| person.today = 0;
        w.sent_today = 0;
    }
    const sending = @min(w.queued, 2);
    w.queued -= sending;
    w.sent_today += sending;
    if (w.tick == calm_from or (w.tick < calm_from and w.percent(1))) restart(w, now);
    if (w.tick < calm_from) {
        const changes = w.prng.random().uintLessThan(u32, 3);
        for (0..changes) |_| actAny(w);
    }
    w.sweep.tick(&w.storage, now);
    if (w.storage.exchange != null) try runJob(w, now);
}

/// After the calm: nothing marked, and nobody with a turn to come.
fn checkCalm(w: *const Workload) Error!void {
    for (w.alerts[0..w.alerts_len]) |*alert| if (alert.live and alert.mailing) return error.InvariantBroken;
    for (&w.people) |*person| if (person.due != null) return error.InvariantBroken;
}

fn setUp(w: *Workload, seed: u64) !void {
    w.prng = .init(seed);
    w.random = .{ .prng = .init(seed ^ 0xa1e7) };
    var record: [keys_file.record_size]u8 = @splat(1);
    record[0] = 1;
    try Keys.parse(&record, &w.keys);
    w.alerts_len = 0;
    w.queued = 0;
    w.sent_today = 0;
    // 09:00 UTC: the calm starts after midnight, on a new day.
    w.wall = 1_800_003_600;
    w.day = @divFloor(w.wall, 86_400);
    w.tick = 0;
    w.counts = .{};
    w.storage = .{};
    w.answer = .{};
    for (&w.people, 0..) |*person, at| {
        person.* = .{ .email_on = at != 0, .alerts_on = at != 1 };
        if (at != 2) giveAddress(w, @intCast(at));
    }
    w.counts.addresses = 0;
    w.sweep.init(&w.random, &w.keys, "https://auth.example.org", day_cap, 1);
}

fn runOnce(seed: u64, w: *Workload) Error!Counts {
    setUp(w, seed) catch return error.InvariantBroken;
    while (w.tick < ticks_total) try step(w);
    try checkCalm(w);
    return w.counts;
}

pub fn run(seed: u64) Error!Counts {
    // The workload holds every sealed address: keep it off the stack.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    return counts;
}
