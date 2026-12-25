//! Discord alert workload for the simulation run: the Discord sweep posting people's marked
//! alerts while alerts are made, choices and webhooks change, Discord answers every way it
//! can, Postgres fails and the process restarts.
//!
//! The real sweep (src/alerts/hook_sweep.zig) runs its real jobs against a scripted
//! Postgres that holds people, their webhooks and choices, and their alerts in memory, and
//! answers as src/alerts/hook.zig's statements do. Its posts go to a scripted Discord, which
//! reads the webhook each one names, and answers after a few ticks: 204 (now and then with
//! the last of its rate limit used), a 429 for the webhook or for the app as a whole, 404,
//! 401, 500, no answer, or no answer for a post it did take. Between any two statements the
//! app makes alerts (marked while the kind is chosen for Discord and a webhook is set),
//! turns the choice off and on (off clears the marks), sets, replaces and removes webhooks,
//! asks for tests and deletes alerts. Jobs fail now and then: refused, or the connection
//! lost before or after a statement took effect; and the process restarts, losing its posts
//! in flight (Discord may have taken them).
//!
//! Checked as the run goes:
//!   - no more than two posts are out, and never two for one person;
//!   - each post goes to its person's webhook as read, and covers only alerts that were
//!     marked under a kind chosen for Discord when it was read;
//!   - no alert is taken by Discord twice, unless an answer to a post covering it was lost
//!     or the process restarted while one was out.
//! At the end, after a calm with no faults and no changes, nothing is left marked, nobody
//! has a turn to come, and no post is out.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs must
//! match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const driver = cc.pg.driver;
const wire = cc.pg.wire;
const tls = cc.net.tls;
const seal = cc.tokens.seal;
const keys_file = cc.tokens.keys;
const Keys = keys_file.Keys;
const hook = cc.alerts.hook;
const sweep_type = cc.alerts.hook_sweep;
const outgoing_type = cc.live.outgoing;
const bindValues = cc.pg.stand_in.bindValues;

pub const Error = error{InvariantBroken};

const people_max: u32 = 4;
const alerts_max: u32 = 4096;
const ticks_total: u64 = 3000;
const calm_from: u64 = 2400;
const tick_s: i64 = 10;
const gather_s: i64 = cc.constants.alert_hook_gather_s;
const lease_s: i64 = cc.constants.alert_hook_lease_s;
const stale_s: i64 = cc.constants.alert_mail_stale_s;
const retry_s = cc.constants.alert_hook_retry_s;
const slots_max = sweep_type.slots_max;
const id_base: u64 = 100_000_000_000_000_000;
const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

const Random = struct {
    prng: std.Random.DefaultPrng,

    pub fn randomBytes(self: *Random, buffer: []u8) cc.io.RandomError!void {
        assert(buffer.len > 0);
        self.prng.random().bytes(buffer);
    }
};

const Storage = struct {
    stopping: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(self: *Storage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == sweep_type.job_tag and now > 0);
        assert(self.exchange == null);
        self.exchange = exchange;
    }
};

/// The alerts a post covers, by index into the workload's alerts.
const Covered = std.StaticBitSet(alerts_max);

/// One post with the scripted Discord.
const Post = struct {
    tag: u64,
    user: u32,
    version: u32,
    reply: []u8,
    covered: Covered,
    answer_at: u64,
};

/// The scripted Discord: the pool's Discord lane and what is behind it.
const Discord = struct {
    w: *Workload = undefined,
    posts: [slots_max]Post = undefined,
    count: u32 = 0,
    done: [slots_max]outgoing_type.Done = undefined,
    done_count: u32 = 0,

    pub fn submitHook(self: *Discord, tag: u64, request: tls.Request) outgoing_type.SubmitError!void {
        request.check();
        assert(request.host == .discord);
        if (self.count == slots_max) return error.PoolFull;
        return self.w.takePost(tag, request) catch {
            self.w.broken = true;
            return error.PoolFull;
        };
    }

    pub fn nextHookDone(self: *Discord) ?outgoing_type.Done {
        if (self.done_count == 0) return null;
        self.done_count -= 1;
        return self.done[self.done_count];
    }
};

const Sweep = sweep_type.Sweep(Discord);

const Person = struct {
    /// The webhook's version: 0 for none. Its ID names the person and the version.
    version: u32 = 0,
    sealed: seal.Sealed = undefined,
    discord_on: bool = false,
    marks: i64 = 0,
    due: ?i64 = null,
    not_before: ?i64 = null,
    tries: u8 = 0,
    testing: bool = false,
    tested_at: ?i64 = null,
    /// What the last pick covered, until the post is handed to Discord.
    picked: Covered = .empty,
};

const Alert = struct {
    id: i64 = 0,
    user: u32 = 0,
    made: i64 = 0,
    live: bool = false,
    posting: bool = false,
    /// Times Discord took a post covering it, and whether a second is allowed.
    taken: u8 = 0,
    twice_allowed: bool = false,
};

pub const Counts = struct {
    trace: u64 = fnv_offset,
    jobs: u64 = 0,
    picks: u64 = 0,
    posts: u64 = 0,
    tests: u64 = 0,
    alerts_taken: u64 = 0,
    posted: u64 = 0,
    failed: u64 = 0,
    limited: u64 = 0,
    globals: u64 = 0,
    gone: u64 = 0,
    lost: u64 = 0,
    changed: u64 = 0,
    dropped: u64 = 0,
    made: u64 = 0,
    choices_off: u64 = 0,
    webhooks: u64 = 0,
    failures: u64 = 0,
    restarts: u64 = 0,
};

const Workload = struct {
    prng: std.Random.DefaultPrng,
    random: Random,
    keys: Keys,
    sweep: Sweep,
    storage: Storage,
    discord: Discord,
    people: [people_max]Person,
    alerts: [alerts_max]Alert,
    alerts_len: u32,
    wall: i64,
    tick: u64,
    broken: bool,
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

    /// A post handed to Discord: to the person's webhook as read, covering what was read.
    fn takePost(w: *Workload, tag: u64, request: tls.Request) Error!void {
        const path_at = "POST /api/webhooks/".len;
        if (!std.mem.startsWith(u8, request.bytes, "POST /api/webhooks/")) return error.InvariantBroken;
        const slash = std.mem.findScalarPos(u8, request.bytes, path_at, '/') orelse return error.InvariantBroken;
        const id = std.fmt.parseUnsigned(u64, request.bytes[path_at..slash], 10) catch return error.InvariantBroken;
        const user: u32 = @intCast((id - id_base) / 1000);
        if (user >= people_max) return error.InvariantBroken;
        // Never two posts out for one person.
        for (w.discord.posts[0..w.discord.count]) |*post| if (post.user == user) return error.InvariantBroken;
        const person = &w.people[user];
        const delay = w.prng.random().uintLessThan(u64, 3);
        w.discord.posts[w.discord.count] = .{ .tag = tag, .user = user, .version = @intCast((id - id_base) % 1000), .reply = request.response, .covered = person.picked, .answer_at = w.tick + delay };
        w.discord.count += 1;
        person.picked = .empty;
        w.counts.posts += 1;
        if (std.mem.find(u8, request.bytes, "Test post from Coalition Connection") != null) w.counts.tests += 1;
        w.fold(id);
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

    fn head(self: *Answer, oids: []const i32) void {
        assert(oids.len > 0 and oids.len <= 12);
        var body: [2 + 12 * 20]u8 = undefined;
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

const Statement = enum { pick, posted, failed, limited, gone, drop, hold };

const Written = struct {
    statement: Statement,
    values: [8]?[]const u8,
    count: u32,
};

fn statementOf(sql: []const u8) Error!Statement {
    const texts = [_]struct { Statement, []const u8 }{
        .{ .pick, hook.Pick.text },       .{ .posted, hook.Posted.text }, .{ .failed, hook.Failed.text },
        .{ .limited, hook.Limited.text }, .{ .gone, hook.Gone.text },     .{ .drop, hook.Drop.text },
        .{ .hold, hook.Hold.text },
    };
    for (texts) |pair| {
        if (std.mem.startsWith(u8, sql, pair[1][0..@min(60, pair[1].len)])) return pair[0];
    }
    return error.InvariantBroken;
}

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
                written.statement = try statementOf(sql);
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

fn marked(w: *const Workload, alert: *const Alert) bool {
    return alert.live and alert.posting and alert.made >= w.wall - stale_s and w.people[alert.user].discord_on;
}

/// The next turn once something is left: `gather_s` on, and no sooner than Discord allows.
fn again(w: *const Workload, person: *const Person) i64 {
    return @max(w.wall + gather_s, person.not_before orelse 0);
}

/// `Pick`: clears stale marks, then takes the person whose turn came first, holding them.
fn answerPick(w: *Workload) Error!void {
    for (w.alerts[0..w.alerts_len]) |*alert| {
        if (alert.live and alert.posting and alert.made < w.wall - stale_s) alert.posting = false;
    }
    w.answer.head(&.{ 21, 20, 25, 20, 20, 20, 21, 21, 21, 17, 17, 17 });
    var who: ?u32 = null;
    for (&w.people, 0..) |*person, at| {
        const due = person.due orelse continue;
        if (person.version == 0 or due > w.wall) continue;
        if (who == null or due < w.people[who.?].due.?) who = @intCast(at);
    }
    const user = who orelse return w.answer.end();
    const person = &w.people[user];
    person.due = w.wall + lease_s;
    w.counts.picks += 1;
    var count: i64 = 0;
    var newest: i64 = 0;
    person.picked = .empty;
    for (w.alerts[0..w.alerts_len], 0..) |*alert, index| {
        if (alert.user != user or !marked(w, alert)) continue;
        count += 1;
        newest = alert.id;
        if (!person.testing) person.picked.set(index);
    }
    try headAndAlerts(w, user, count, newest);
}

fn headAndAlerts(w: *Workload, user: u32, count: i64, newest: i64) Error!void {
    const person = &w.people[user];
    const sealed = &person.sealed;
    const testing_flag = be(i16, @intFromBool(person.testing));
    const version = be(i16, seal.version);
    const key = be(i16, sealed.key_id);
    w.answer.row(&.{ &be(i16, 0), &be(i64, user + 1), if (user % 2 == 0) "Europe/Paris" else null, &be(i64, person.marks), &be(i64, count), &be(i64, newest), &testing_flag, &version, &key, &sealed.nonce, &sealed.tag, sealed.ciphertextSlice() });
    var listed: u32 = 0;
    for (w.alerts[0..w.alerts_len]) |*alert| {
        if (alert.user != user or !marked(w, alert) or listed == hook.listed_max) continue;
        listed += 1;
        var name: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&name, "Pilot {d}", .{alert.id}) catch unreachable;
        w.answer.row(&.{ &be(i16, 1), &be(i64, alert.id), text, &be(i64, 90000001), null, &be(i64, alert.made), &be(i16, 1), &be(i16, 2), null, null, null, null });
    }
    w.answer.end();
    w.fold(user);
}

/// One person's row matching nonce `bytes`: the webhook read is still theirs.
fn sameWebhook(person: *const Person, bytes: ?[]const u8) Error!bool {
    const nonce = bytes orelse return error.InvariantBroken;
    if (nonce.len != seal.nonce_length) return error.InvariantBroken;
    return person.version != 0 and std.mem.eql(u8, nonce, &person.sealed.nonce);
}

fn unmark(w: *Workload, user: u32, newest: i64) void {
    assert(user < people_max);
    for (w.alerts[0..w.alerts_len]) |*alert| {
        if (alert.user == user and alert.posting and alert.id <= newest) alert.posting = false;
    }
}

/// Whether anything is left to post after a write, as `left_sql` says.
fn left(person: *const Person, marks: i64, keep: i16, newest: i64) bool {
    return !(person.marks == marks and keep == 0 and !(person.testing and newest > 0));
}

/// `Posted` and `Failed`, as written.
fn answerAfterPost(w: *Workload, written: *const Written, user: u32) Error!bool {
    const person = &w.people[user];
    const newest = try int(i64, written.values[1]);
    const marks = try int(i64, written.values[2]);
    const keep = try int(i16, written.values[3]);
    const same = try sameWebhook(person, written.values[4]);
    if (written.statement == .posted) {
        if (written.count != 6) return error.InvariantBroken;
        unmark(w, user, newest);
        if (!same) return false;
        const wait = try int(i64, written.values[5]);
        if (newest > 0) person.tries = 0;
        person.testing = person.testing and newest > 0;
        person.not_before = if (wait > 0) w.wall + wait else null;
        person.due = if (left(person, marks, keep, newest)) @max(w.wall + gather_s, w.wall + wait) else null;
        return true;
    }
    if (written.count != 5 or !same) return same;
    if (person.tries >= retry_s.len) {
        unmark(w, user, newest);
        person.tries = 0;
        person.testing = person.testing and newest > 0;
        person.due = if (left(person, marks, keep, newest)) again(w, person) else null;
    } else {
        person.due = @max(w.wall + retry_s[person.tries], person.not_before orelse 0);
        person.tries += 1;
    }
    return true;
}

/// Every write: its effect, then its one row when it found the webhook read.
fn answerWrite(w: *Workload, written: *const Written) Error!void {
    const id = try int(i64, written.values[0]);
    if (id < 1 or id > people_max) return error.InvariantBroken;
    const user: u32 = @intCast(id - 1);
    const person = &w.people[user];
    const found = switch (written.statement) {
        .posted, .failed => try answerAfterPost(w, written, user),
        .limited => found: {
            if (!try sameWebhook(person, written.values[2])) break :found false;
            const wait = try int(i64, written.values[1]);
            person.due = w.wall + wait;
            person.not_before = w.wall + wait;
            break :found true;
        },
        .gone => found: {
            if (!try sameWebhook(person, written.values[1])) break :found false;
            person.version = 0;
            person.due = null;
            unmark(w, user, std.math.maxInt(i64));
            break :found true;
        },
        .drop => found: {
            if (!try sameWebhook(person, written.values[2])) break :found false;
            person.due = if (person.marks == try int(i64, written.values[1]) and !person.testing) null else again(w, person);
            w.counts.dropped += 1;
            break :found true;
        },
        .hold => found: {
            if (person.version == 0) break :found false;
            person.due = w.wall + cc.constants.alert_hook_hold_s;
            break :found true;
        },
        .pick => unreachable,
    };
    if (!found) w.counts.changed += 1;
    switch (written.statement) {
        .posted => w.counts.posted += 1,
        .failed => w.counts.failed += 1,
        .limited => w.counts.limited += 1,
        .gone => w.counts.gone += 1,
        .drop, .hold, .pick => {},
    }
    w.answer.head(&.{20});
    if (found) w.answer.row(&.{&be(i64, user + 1)});
    w.answer.end();
    w.fold(user + 0x100 * @as(u64, @backingInt(written.statement)));
}

/// Discord takes a post: each alert it covers is counted, and must not have been taken
/// before unless a second take was allowed.
fn take(w: *Workload, post: *const Post) Error!void {
    var iterator = post.covered.iterator(.{});
    var count: u32 = 0;
    while (iterator.next()) |index| : (count += 1) {
        assert(count < alerts_max);
        const alert = &w.alerts[index];
        if (alert.taken > 0 and !alert.twice_allowed) return error.InvariantBroken;
        alert.taken +|= 1;
        w.counts.alerts_taken += 1;
    }
    // A post to a webhook replaced since it was read goes to the old one: still the person's.
    assert(post.version > 0);
}

/// Marks a post's alerts as allowed a second take: its answer was lost, or the process
/// restarted while it was out.
fn allowTwice(w: *Workload, post: *const Post) void {
    var iterator = post.covered.iterator(.{});
    var count: u32 = 0;
    while (iterator.next()) |index| : (count += 1) {
        assert(count < alerts_max);
        w.alerts[index].twice_allowed = true;
    }
}

const replies = [_][]const u8{
    "HTTP/1.1 204 No Content\r\n\r\n",
    "HTTP/1.1 204 No Content\r\nX-RateLimit-Remaining: 0\r\nX-RateLimit-Reset-After: 2.5\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 20\r\n\r\n{\"retry_after\": 1.5}",
    "HTTP/1.1 429 Too Many Requests\r\nX-RateLimit-Global: true\r\nRetry-After: 30\r\nContent-Length: 0\r\n\r\n",
    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n",
    "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n",
    "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n",
};

/// Answers each post whose time has come, as Discord might; in the calm, always 204.
fn answerPosts(w: *Workload) Error!void {
    var at: u32 = 0;
    while (at < w.discord.count) {
        const post = w.discord.posts[at];
        if (post.answer_at > w.tick) {
            at += 1;
            continue;
        }
        const draw = if (w.tick >= calm_from) 0 else w.prng.random().uintLessThan(u32, 100);
        const which: ?usize = if (draw < 59) 0 else if (draw < 63) 1 else if (draw < 68) 2 else if (draw < 71) 3 else if (draw < 73) 4 else if (draw < 74) 5 else if (draw < 84) 6 else null;
        var result: cc.net.tls.FetchError!u32 = error.ConnectionFailed;
        if (which) |index| {
            @memcpy(post.reply[0..replies[index].len], replies[index]);
            result = @intCast(replies[index].len);
            if (index <= 1) try take(w, &post);
            if (index == 3) w.counts.globals += 1;
        } else {
            w.counts.lost += 1;
            // Half the posts with no answer were taken all the same.
            if (draw >= 92) {
                allowTwice(w, &post);
                try take(w, &post);
            }
        }
        w.discord.done[w.discord.done_count] = .{ .tag = post.tag, .result = result };
        w.discord.done_count += 1;
        w.discord.count -= 1;
        w.discord.posts[at] = w.discord.posts[w.discord.count];
        w.fold(post.tag + 0x10 * @as(u64, which orelse 9));
    }
    assert(w.discord.count + w.discord.done_count <= slots_max);
}

/// A person's new webhook, sealed as the app seals it; its state starts afresh.
fn setWebhook(w: *Workload, user: u32) void {
    assert(user < people_max);
    const person = &w.people[user];
    const version = (person.version % 999) + 1;
    var text: [48]u8 = undefined;
    const stored = std.fmt.bufPrint(&text, "{d}/tok{d}", .{ id_base + user * 1000 + version, user }) catch unreachable;
    var webhook: hook.Webhook = .{};
    @memcpy(webhook.bytes[0..stored.len], stored);
    webhook.len = @intCast(stored.len);
    hook.sealWebhook(Random, &w.random, &w.keys, user + 1, &webhook, &person.sealed) catch unreachable;
    person.version = version;
    person.due = null;
    person.not_before = null;
    person.tries = 0;
    person.testing = false;
    unmark(w, user, std.math.maxInt(i64));
    w.counts.webhooks += 1;
}

/// The app between statements, for one person: an alert made, the choice turned off or
/// on, the webhook set, replaced or removed, a test asked for, or an alert deleted.
fn act(w: *Workload, user: u32) void {
    assert(user < people_max);
    const person = &w.people[user];
    const draw = w.prng.random().uintLessThan(u32, 100);
    if (draw < 55 and w.alerts_len < alerts_max) {
        const posting = person.discord_on and person.version != 0;
        w.alerts[w.alerts_len] = .{ .id = w.alerts_len + 1, .user = user, .made = w.wall, .live = true, .posting = posting };
        w.alerts_len += 1;
        w.counts.made += 1;
        if (posting) {
            person.marks += 1;
            person.due = person.due orelse again(w, person);
        }
    } else if (draw < 65) {
        person.discord_on = !person.discord_on;
        // Off clears the marks; on never marks older alerts.
        unmark(w, user, std.math.maxInt(i64));
        if (!person.discord_on) w.counts.choices_off += 1;
    } else if (draw < 72) {
        setWebhook(w, user);
    } else if (draw < 75) {
        person.version = 0;
        person.due = null;
        unmark(w, user, std.math.maxInt(i64));
    } else if (draw < 85) {
        const ready = person.version != 0 and (person.tested_at == null or person.tested_at.? <= w.wall - 60);
        if (ready) {
            person.testing = true;
            person.tested_at = w.wall;
            person.due = @min(person.due orelse w.wall, @max(w.wall, person.not_before orelse w.wall));
        }
    } else if (w.alerts_len > 0) {
        w.alerts[w.prng.random().uintLessThan(u32, w.alerts_len)].live = false;
    }
    w.fold(user ^ (@as(u64, draw) << 8));
}

fn actAny(w: *Workload) void {
    act(w, w.prng.random().uintLessThan(u32, people_max));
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
    while (statements < 3 * sweep_type.people_max + slots_max + 1) : (statements += 1) {
        const faulty = w.tick < calm_from;
        if (faulty and w.percent(3)) return lose(w, now);
        if (faulty and w.percent(25)) actAny(w);
        const written = try readWritten(writer.written());
        w.answer.length = 0;
        if (faulty and w.percent(2)) {
            w.answer.refuse("57014");
        } else switch (written.statement) {
            .pick => try answerPick(w),
            else => try answerWrite(w, &written),
        }
        // The answer lost after the statement took effect.
        if (faulty and w.percent(3)) return lose(w, now);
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

fn lose(w: *Workload, now: u64) void {
    assert(w.sweep.state == .running);
    w.counts.failures += 1;
    w.sweep.onDone(.{ .tag = sweep_type.job_tag, .result = error.ConnectionUnavailable }, now);
}

/// A new process: its sweep starts afresh, and the posts it had out are gone with it,
/// though Discord may have taken them.
fn restart(w: *Workload, now: u64) Error!void {
    assert(w.sweep.state != .running);
    for (w.discord.posts[0..w.discord.count]) |*post| {
        allowTwice(w, post);
        if (w.percent(50)) try take(w, post);
    }
    w.discord.count = 0;
    w.discord.done_count = 0;
    for (&w.people) |*person| person.picked = .empty;
    w.sweep.init(&w.keys, "https://auth.example.org", &w.discord, now);
    w.storage = .{};
    w.counts.restarts += 1;
}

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
    if (w.tick == calm_from or (w.tick < calm_from and w.percent(1))) try restart(w, now);
    if (w.tick < calm_from and w.percent(30)) actAny(w);
    try answerPosts(w);
    w.sweep.tick(&w.storage, now);
    if (w.broken) return error.InvariantBroken;
    w.sweep.checkInvariants();
    if (w.storage.exchange != null) try runJob(w, now);
    // Posts the job wrote go at the next tick; out at once in this one when ready.
    w.sweep.tick(&w.storage, now);
    if (w.broken) return error.InvariantBroken;
    if (w.storage.exchange != null) try runJob(w, now);
}

/// After the calm: nothing marked, nobody with a turn to come, nothing out.
fn checkCalm(w: *const Workload) Error!void {
    for (w.alerts[0..w.alerts_len]) |*alert| if (alert.live and alert.posting) return error.InvariantBroken;
    for (&w.people) |*person| if (person.due != null) return error.InvariantBroken;
    if (w.discord.count != 0 or w.discord.done_count != 0) return error.InvariantBroken;
    for (w.sweep.slots) |slot| if (slot.state != .free) return error.InvariantBroken;
}

fn setUp(w: *Workload, seed: u64) !void {
    w.prng = .init(seed);
    w.random = .{ .prng = .init(seed ^ 0xd15c) };
    var record: [keys_file.record_size]u8 = @splat(1);
    record[0] = 1;
    try Keys.parse(&record, &w.keys);
    w.alerts_len = 0;
    w.wall = 1_800_003_600;
    w.tick = 0;
    w.broken = false;
    w.counts = .{};
    w.storage = .{};
    w.answer = .{};
    w.discord = .{ .w = w };
    for (&w.people, 0..) |*person, at| {
        person.* = .{ .discord_on = at != 0 };
        if (at != 1) setWebhook(w, @intCast(at));
    }
    w.counts.webhooks = 0;
    w.sweep.init(&w.keys, "https://auth.example.org", &w.discord, 1);
}

fn runOnce(seed: u64, w: *Workload) Error!Counts {
    setUp(w, seed) catch return error.InvariantBroken;
    while (w.tick < ticks_total) try step(w);
    try checkCalm(w);
    return w.counts;
}

pub fn run(seed: u64) Error!Counts {
    // The workload holds every alert and the sweep's buffers: keep it off the stack.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again_counts = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again_counts)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    return counts;
}
