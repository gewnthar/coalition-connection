//! The Discord alert sweep (roadmap core 73): posts each person's new alerts to their
//! webhook, through src/alerts/hook.zig's statements and the outgoing pool's Discord lane.
//!
//! Job:
//!   Holds `alert_hook_requests_max` slots, one post each. Each tick takes the posts that
//!   ended and reads Discord's answers, hands the posts that are ready to the pool, and,
//!   when an answer waits to be written or (once every `alert_hook_interval_ns`) a slot is
//!   free, submits one job to the Postgres driver. The job first writes each answer
//!   (`Posted`, `Failed`, `Limited` or `Gone`), then takes up to `alert_hook_people_max`
//!   people whose turn came (`Pick`), one for each free slot: a person with nothing marked
//!   and no test waiting has their turn cleared (`Drop`); one whose webhook doesn't open
//!   under the key file, or whose rows don't decode, waits (`Hold`), with a warning (only
//!   Discord's answer forgets a webhook), so one person's trouble never holds up anyone else's posts;
//!   anyone else's post is written into a free slot, the webhook opened only to write it.
//!   A person already in a slot is left for the next look: one post at a time a person.
//!
//!   A 429 that names the app as a whole (`global`) stops every pick until its wait is
//!   over. An answer that can't be written (Postgres down or refusing) stays in its slot,
//!   and the next job writes it; the person's hold in `Pick` keeps them from being taken
//!   again meanwhile. Log lines name a person's ID, an HTTP status and an error's name,
//!   never a webhook or a text. A slot's request, which holds the webhook, and its reply
//!   are wiped as soon as the answer is read.
//!
//! Inputs:
//!   The keys; the site's origin; the outgoing pool's Discord results (untrusted); the
//!   driver's results; rows read back (untrusted); the monotonic time.
//!
//! Outputs:
//!   Driver jobs and posts; counts; log lines.
//!
//! Limits (src/constants.zig): alert_hook_interval_ns, alert_hook_people_max,
//! alert_hook_requests_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const tls = @import("../net/tls.zig");
const Keys = @import("../tokens/keys.zig").Keys;
const tz = @import("../tz/root.zig");
const mail = @import("mail.zig");
const hook = @import("hook.zig");

pub const interval_ns: u64 = constants.alert_hook_interval_ns;
pub const people_max: u8 = constants.alert_hook_people_max;
pub const slots_max: u32 = constants.alert_hook_requests_max;

/// The tag the sweep's jobs carry: below 16 bits, so it is never one of the login's.
pub const job_tag: u64 = 0xd15c;

comptime {
    assert(job_tag != @import("mail_sweep.zig").job_tag and job_tag < 1 << 16);
    assert(slots_max >= 1 and people_max >= 1 and people_max <= slots_max);
}

pub const Error = hook.RowError || query.Error || error{
    /// A read returned more rows than its LIMIT, or a write more than its one row.
    RowsTooMany,
    /// Postgres refused a statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
    /// The person's webhook didn't open under the key file.
    WebhookUnopened,
};

pub const State = enum(u8) { idle, running };
pub const Phase = enum(u8) { write, pick, drop, hold, done };

const SlotState = enum(u8) {
    free,
    /// Written by the running job, or after it: handed to the pool at the next tick.
    claimed,
    /// With the pool.
    posting,
    /// Answered, with the answer still to write.
    answered,
};

/// One post: whose, what it covers, and its request and reply.
const Slot = struct {
    state: SlotState = .free,
    user: u64 = 0,
    /// The newest alert it unmarks once it goes (0 for a test post).
    newest: i64 = 0,
    marks: i64 = 0,
    /// Alerts left marked behind a test post.
    keep: bool = false,
    nonce: [24]u8 = @splat(0),
    answer: hook.Answer = .{ .outcome = .failed, .status = 0, .wait_s = 0, .global = false },
    request_len: u32 = 0,
    request: [hook.request_size_max]u8 = undefined,
    reply: [hook.reply_size_max]u8 = undefined,

    fn wipe(slot: *Slot) void {
        std.crypto.secureZero(u8, &slot.request);
        std.crypto.secureZero(u8, &slot.reply);
        slot.request_len = 0;
        assert(slot.state == .posting);
    }
};

/// What happened to each post and person.
pub const Counts = struct {
    posted: u64 = 0,
    failed: u64 = 0,
    limited: u64 = 0,
    gone: u64 = 0,
    dropped: u64 = 0,
    /// Rows that didn't decode, or a post that didn't fit: the person waits.
    troubled: u64 = 0,
    /// A write found the webhook replaced or removed since the read.
    changed: u64 = 0,
    pool_full: u64 = 0,
    jobs_failed: u64 = 0,
};

pub fn Sweep(comptime Outgoing: type) type {
    return struct {
        const Self = @This();

        keys: *const Keys,
        origin: []const u8,
        outgoing: *Outgoing,
        state: State = .idle,
        next_at: u64,
        /// No pick before this: a 429 for the app as a whole.
        paused_until: u64 = 0,
        phase: Phase = .done,
        query: query.Query = undefined,
        slots: [slots_max]Slot = @splat(.{}),
        /// The slot whose answer is being written.
        writing: u32 = 0,
        /// The person read, and the alerts read for them.
        headed: bool = false,
        person: hook.Person = undefined,
        listed: [hook.listed_max]mail.Listed = undefined,
        listed_count: u32 = 0,
        picks: u8 = 0,
        /// The running write returned its row.
        written: bool = false,
        zone: tz.Zone = undefined,
        trouble: ?Error = null,
        failure: ?Error = null,
        sqlstate: ?[5]u8 = null,
        counts: Counts = .{},

        /// Sets up the sweep in place: it is too large to copy.
        pub fn init(self: *Self, keys: *const Keys, origin: []const u8, outgoing: *Outgoing, now: u64) void {
            assert(keys.count >= 1 and std.mem.startsWith(u8, origin, "https://"));
            assert(origin.len <= constants.sso_callback_url_size_max);
            self.* = .{ .keys = keys, .origin = origin, .outgoing = outgoing, .next_at = now };
        }

        /// Takes ended posts, hands ready ones to the pool, and submits a job when there is
        /// an answer to write or a free slot at the interval. `storage` is the driver, or a
        /// stand-in with the same `stopping` and `submit`.
        pub fn tick(self: *Self, storage: anytype, now: u64) void {
            assert(self.state != .idle or self.phase == .done);
            assert(self.writing < slots_max);
            self.takeAnswers(now);
            self.post(now);
            if (self.state != .idle or storage.stopping or now < self.next_at) return;
            const answers = self.holds(.answered);
            const picking = now >= self.paused_until and self.holds(.free);
            if (!answers and !picking) return;
            self.phase = .done;
            // A pause stops the picks, not the answers' writes.
            self.picks = if (picking) 0 else people_max;
            self.failure = null;
            storage.submit(job_tag, .{ .context = self, .start = start, .receive = receive }, now) catch |err| {
                // Only a full line refuses a job: try again after the interval.
                assert(err == error.QueueFull);
                self.next_at = now + interval_ns;
                return;
            };
            self.state = .running;
        }

        /// Takes the job's end: the next job, for answers left or picks, an interval on.
        pub fn onDone(self: *Self, done: driver.Done, now: u64) void {
            assert(done.tag == job_tag);
            assert(self.state == .running);
            self.state = .idle;
            self.phase = .done;
            self.next_at = now + interval_ns;
            if (done.result) |_| {} else |err| {
                self.counts.jobs_failed += 1;
                if (err == error.ExchangeFailed) std.log.warn("alerts to Discord: a job failed: {t}", .{self.failure.?});
            }
            assert(self.next_at > now);
        }

        fn holds(self: *const Self, state: SlotState) bool {
            assert(self.writing < slots_max);
            for (&self.slots) |*slot| if (slot.state == state) return true;
            assert(state != .free or self.picks <= people_max);
            return false;
        }

        fn holdsUser(self: *const Self, user: u64) bool {
            assert(user > 0);
            for (&self.slots) |*slot| if (slot.state != .free and slot.user == user) return true;
            assert(self.slots.len == slots_max);
            return false;
        }

        /// Reads each ended post's answer, and wipes its request and reply.
        fn takeAnswers(self: *Self, now: u64) void {
            assert(self.writing < slots_max);
            var taken: u32 = 0;
            while (taken < slots_max) : (taken += 1) {
                const done = self.outgoing.nextHookDone() orelse break;
                assert(done.tag < slots_max);
                const slot = &self.slots[@intCast(done.tag)];
                assert(slot.state == .posting and slot.request_len > 0);
                slot.answer = hook.classify(done.result, &slot.reply);
                slot.wipe();
                slot.state = .answered;
                if (slot.answer.outcome == .limited and slot.answer.global) {
                    self.paused_until = @max(self.paused_until, now + @as(u64, slot.answer.wait_s) * std.time.ns_per_s);
                }
            }
        }

        /// Hands each claimed post to the pool; one refused tries again at the next tick.
        fn post(self: *Self, now: u64) void {
            assert(self.writing < slots_max);
            // A wait for the app as a whole holds back the posts already written too.
            if (now < self.paused_until) return;
            for (&self.slots, 0..) |*slot, index| {
                if (slot.state != .claimed) continue;
                assert(slot.request_len > 0 and slot.user > 0);
                const request: tls.Request = .{ .host = .discord, .bytes = slot.request[0..slot.request_len], .response = &slot.reply };
                self.outgoing.submitHook(index, request) catch {
                    self.counts.pool_full += 1;
                    continue;
                };
                slot.state = .posting;
            }
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.state == .running and self.phase == .done);
            assert(self.picks <= people_max);
            _ = self.next(writer) catch |err| return self.fail(err);
            assert(writer.written().len > 0);
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.phase != .done and self.state == .running);
            assert(self.failure == null);
            const step = self.query.receive(frame) catch |err| return self.fail(err);
            switch (step) {
                .pending => return .pending,
                .row => |row| {
                    var fields = row;
                    self.takeRow(&fields) catch |err| {
                        // Once the row names its person, their trouble is theirs alone.
                        if (self.phase != .pick or self.person.user == 0) return self.fail(err);
                        if (self.trouble == null) self.trouble = err;
                    };
                    return .pending;
                },
                .done => |outcome| return self.advance(outcome, writer) catch |err| return self.fail(err),
            }
        }

        fn takeRow(self: *Self, row: *query.Row) Error!void {
            assert(self.phase != .done);
            assert(self.listed_count <= hook.listed_max);
            if (self.phase != .pick) {
                // Each write returns its one row at most.
                if (self.written) return error.RowsTooMany;
                const user = if (self.phase == .write) self.slots[self.writing].user else self.person.user;
                try hook.decodeWritten(try row.field(), user);
                self.written = true;
                return;
            }
            const shape = try hook.decodeShape(try row.field());
            // Once in trouble, the rest of the person's rows are passed over.
            if (self.trouble != null and shape == 1) return;
            if (shape == 0) {
                if (self.headed) return error.RowsTooMany;
                try hook.decodePerson(&self.person, row);
                self.headed = true;
                return;
            }
            if (!self.headed or self.listed_count == hook.listed_max) return error.RowsTooMany;
            const previous = if (self.listed_count == 0) 0 else self.listed[self.listed_count - 1].id;
            try hook.decodeListed(&self.listed[self.listed_count], row, previous, &self.person);
            self.listed_count += 1;
        }

        /// A statement ended: start the next, or end the job.
        fn advance(self: *Self, outcome: query.Outcome, writer: *wire.Writer) Error!driver.Exchange.Step {
            assert(self.phase != .done);
            assert(self.listed_count <= hook.listed_max);
            if (outcome.sqlstate) |sqlstate| {
                self.sqlstate = sqlstate;
                return error.QueryRefused;
            }
            switch (self.phase) {
                .write => {
                    const slot = &self.slots[self.writing];
                    assert(slot.state == .answered);
                    if (!self.written) self.counts.changed += 1;
                    slot.* = .{};
                },
                .pick => {
                    // Trouble comes only once a row named its person.
                    if (self.trouble) |err| {
                        self.picks += 1;
                        return self.startHold(err, writer);
                    }
                    if (!self.headed) return self.end();
                    self.picks += 1;
                    // One post at a time a person: the next look takes them again.
                    if (self.holdsUser(self.person.user)) return self.end();
                    if (self.listed_count > self.person.marked) return self.startHold(error.RowsTooMany, writer);
                    // Alerts counted marked come listed, up to the limit: a head without them is
                    // a row that doesn't hold together.
                    const expected = @min(self.person.marked, hook.listed_max);
                    if (!self.person.testing and self.listed_count < expected) return self.startHold(error.RowsTooMany, writer);
                    if (self.person.marked == 0 and !self.person.testing) return self.startDrop(writer);
                    // A webhook that doesn't open under the key file waits, as an address
                    // does: the key may come back, and only Discord forgets a webhook.
                    self.claim() catch |err| return self.startHold(err, writer);
                },
                .drop, .hold => if (!self.written) {
                    self.counts.changed += 1;
                },
                .done => unreachable,
            }
            return self.next(writer);
        }

        /// The job's next statement: an answer to write, else a pick while a slot is free,
        /// else the end.
        fn next(self: *Self, writer: *wire.Writer) Error!driver.Exchange.Step {
            assert(self.state == .running);
            assert(self.picks <= people_max);
            self.written = false;
            self.sqlstate = null;
            for (&self.slots, 0..) |*slot, index| {
                if (slot.state != .answered) continue;
                self.writing = @intCast(index);
                self.phase = .write;
                self.query = try self.startWrite(writer);
                return .pending;
            }
            if (self.picks == people_max or !self.holds(.free)) return self.end();
            self.phase = .pick;
            self.headed = false;
            self.person.user = 0;
            self.trouble = null;
            self.listed_count = 0;
            self.query = try query.startExtended(writer, hook.Pick, &.{});
            return .pending;
        }

        /// The statement that writes the answer in slot `writing`.
        fn startWrite(self: *Self, writer: *wire.Writer) query.Error!query.Query {
            const slot = &self.slots[self.writing];
            assert(slot.state == .answered and slot.user > 0);
            assert(self.phase == .write and slot.request_len == 0);
            const user: i64 = @intCast(slot.user);
            const keep: i16 = @intFromBool(slot.keep);
            const answer = slot.answer;
            switch (answer.outcome) {
                .posted => self.counts.posted += 1,
                .failed => {
                    self.counts.failed += 1;
                    std.log.warn("alerts to Discord: user {d}'s post failed: status {d}", .{ slot.user, answer.status });
                },
                .limited => self.counts.limited += 1,
                .gone => {
                    self.counts.gone += 1;
                    std.log.warn("alerts to Discord: user {d}'s webhook is gone (status {d}): forgotten", .{ slot.user, answer.status });
                },
            }
            return switch (answer.outcome) {
                .posted => query.startExtended(writer, hook.Posted, &.{ .{ .int8 = user }, .{ .int8 = slot.newest }, .{ .int8 = slot.marks }, .{ .int2 = keep }, .{ .bytea = &slot.nonce }, .{ .int8 = answer.wait_s } }),
                .failed => query.startExtended(writer, hook.Failed, &.{ .{ .int8 = user }, .{ .int8 = slot.newest }, .{ .int8 = slot.marks }, .{ .int2 = keep }, .{ .bytea = &slot.nonce } }),
                .limited => query.startExtended(writer, hook.Limited, &.{ .{ .int8 = user }, .{ .int8 = answer.wait_s }, .{ .bytea = &slot.nonce } }),
                .gone => query.startExtended(writer, hook.Gone, &.{ .{ .int8 = user }, .{ .bytea = &slot.nonce } }),
            };
        }

        /// The person read has nothing to post: their turn is cleared.
        fn startDrop(self: *Self, writer: *wire.Writer) Error!driver.Exchange.Step {
            assert(self.headed and self.person.user > 0);
            assert(self.person.marked == 0 and !self.person.testing);
            const user: i64 = @intCast(self.person.user);
            const nonce: []const u8 = &self.person.webhook.nonce;
            self.counts.dropped += 1;
            self.phase = .drop;
            self.written = false;
            self.query = try query.startExtended(writer, hook.Drop, &.{ .{ .int8 = user }, .{ .int8 = self.person.marks }, .{ .bytea = nonce } });
            return .pending;
        }

        /// Something about the person read went wrong: they wait, with a warning.
        fn startHold(self: *Self, err: Error, writer: *wire.Writer) Error!driver.Exchange.Step {
            assert(self.person.user > 0);
            assert(self.phase == .pick);
            std.log.warn("alerts to Discord: user {d} waits an hour: {t}", .{ self.person.user, err });
            self.counts.troubled += 1;
            self.phase = .hold;
            self.written = false;
            self.query = try query.startExtended(writer, hook.Hold, &.{.{ .int8 = @intCast(self.person.user) }});
            return .pending;
        }

        /// Writes the person's post into a free slot: their alerts, or a test line. The
        /// webhook is open only while the request is written.
        fn claim(self: *Self) error{WebhookUnopened}!void {
            assert(self.phase == .pick and self.headed);
            assert(self.person.marked > 0 or self.person.testing);
            const index = for (&self.slots, 0..) |*slot, at| {
                if (slot.state == .free) break at;
            } else unreachable; // A pick runs only while a slot is free.
            const slot = &self.slots[index];
            var webhook: hook.Webhook = .{};
            defer webhook.wipe();
            hook.openWebhook(self.keys, &self.person.webhook, self.person.user, &webhook) catch return error.WebhookUnopened;
            var content: [hook.content_max]u8 = undefined;
            const testing_post = self.person.testing;
            const text: []const u8 = if (testing_post) hook.test_text else text: {
                const name = self.person.timezone.slice();
                const zoned = name.len > 0 and (if (tz.load(name, &self.zone)) |_| true else |_| false);
                break :text hook.writeContent(&content, self.origin, &self.person, if (zoned) &self.zone else null, self.listed[0..self.listed_count]);
            };
            slot.request_len = hook.writeRequest(&webhook, text, &slot.request) orelse unreachable;
            slot.user = self.person.user;
            slot.newest = if (testing_post) 0 else self.person.newest;
            slot.marks = self.person.marks;
            slot.keep = testing_post and self.person.marked > 0;
            slot.nonce = self.person.webhook.nonce;
            slot.state = .claimed;
            assert(slot.request_len > 0);
        }

        fn end(self: *Self) driver.Exchange.Step {
            assert(self.phase != .done);
            assert(self.picks <= people_max);
            self.phase = .done;
            return .{ .done = .idle };
        }

        fn fail(self: *Self, err: Error) error{ExchangeFailed} {
            assert(self.failure == null);
            assert(self.state == .running);
            self.failure = err;
            return error.ExchangeFailed;
        }

        /// Checks the slots against the pool's lane. Tests and the simulator call it.
        pub fn checkInvariants(self: *const Self) void {
            var out: u32 = 0;
            for (&self.slots) |*slot| {
                assert((slot.state == .free) == (slot.user == 0));
                if (slot.state == .posting) out += 1;
            }
            assert(self.writing < slots_max);
            assert(self.state == .running or self.phase == .done);
        }
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const seal = @import("../tokens/seal.zig");
const keys_file = @import("../tokens/keys.zig");
const Backend = @import("../tokens/test_backend.zig").Backend;
const outgoing_type = @import("../live/outgoing.zig");

const TestRandom = struct {
    prng: std.Random.DefaultPrng = .init(0xd15c),

    pub fn randomBytes(self: *TestRandom, buffer: []u8) @import("../io/root.zig").RandomError!void {
        assert(buffer.len > 0);
        self.prng.random().bytes(buffer);
    }
};

/// The pool's Discord lane, held by the test: posts are kept until answered.
const TestOutgoing = struct {
    full: bool = false,
    tags: [slots_max]u64 = undefined,
    requests: [slots_max][]const u8 = undefined,
    replies: [slots_max][]u8 = undefined,
    count: u32 = 0,
    done: [slots_max]outgoing_type.Done = undefined,
    done_count: u32 = 0,

    pub fn submitHook(self: *TestOutgoing, tag: u64, request: tls.Request) outgoing_type.SubmitError!void {
        request.check();
        assert(request.host == .discord);
        assert(tag < slots_max and self.count <= slots_max);
        if (self.full or self.count == slots_max) return error.PoolFull;
        self.tags[self.count] = tag;
        self.requests[self.count] = request.bytes;
        self.replies[self.count] = request.response;
        self.count += 1;
    }

    pub fn nextHookDone(self: *TestOutgoing) ?outgoing_type.Done {
        if (self.done_count == 0) return null;
        self.done_count -= 1;
        return self.done[self.done_count];
    }

    /// Answers the oldest post with `reply`, or with no answer at all.
    fn answer(self: *TestOutgoing, reply: ?[]const u8) void {
        assert(self.count > 0);
        assert(self.done_count < slots_max);
        const tag = self.tags[0];
        var result: tls.FetchError!u32 = error.ConnectionFailed;
        if (reply) |bytes| {
            @memcpy(self.replies[0][0..bytes.len], bytes);
            result = @intCast(bytes.len);
        }
        self.done[self.done_count] = .{ .tag = tag, .result = result };
        self.done_count += 1;
        self.count -= 1;
        @memmove(self.tags[0..self.count], self.tags[1 .. self.count + 1]);
        @memmove(self.replies[0..self.count], self.replies[1 .. self.count + 1]);
        @memmove(self.requests[0..self.count], self.requests[1 .. self.count + 1]);
    }
};

const TestStorage = struct {
    stopping: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(self: *TestStorage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == job_tag and now > 0);
        assert(self.exchange == null);
        self.exchange = exchange;
    }
};

const TestSweep = Sweep(TestOutgoing);
const test_user: i64 = 5;
const test_origin = "https://auth.example.org";
const pick_oids = [_]i32{ 21, 20, 25, 20, 20, 20, 21, 21, 21, 17, 17, 17 };

const Run = struct {
    random: TestRandom = .{},
    keys: Keys = undefined,
    sweep: TestSweep = undefined,
    outgoing: TestOutgoing = .{},
    storage: TestStorage = .{},
    buffer: [16384]u8 = undefined,
    writer: wire.Writer = undefined,
    exchange: driver.Exchange = undefined,
    sealed: seal.Sealed = undefined,

    fn init(run: *Run) !void {
        const file = keys_file.testFile(1, 1);
        try Keys.parse(&file, &run.keys);
        run.sweep.init(&run.keys, test_origin, &run.outgoing, 1);
        var webhook: hook.Webhook = .{};
        try hook.parseWebhook("https://discord.com/api/webhooks/123456789012345678/tok", &webhook);
        try hook.sealWebhook(TestRandom, &run.random, &run.keys, test_user, &webhook, &run.sealed);
        assert(run.sweep.state == .idle and run.sweep.next_at == 1);
        assert(run.sealed.len == webhook.len);
    }

    /// Ticks at `now`, which must start a job, and starts it.
    fn begin(run: *Run, now: u64) !void {
        run.storage.exchange = null;
        run.sweep.tick(&run.storage, now);
        run.exchange = run.storage.exchange.?;
        run.writer = .init(&run.buffer);
        try run.exchange.start(run.exchange.context, &run.writer);
    }

    fn feed(run: *Run, backend: *const Backend) error{ExchangeFailed}!driver.Exchange.Step {
        run.writer = .init(&run.buffer);
        return backend.feed(run.exchange.context, run.exchange.receive, &run.writer);
    }

    fn wrote(run: *const Run, part: []const u8) bool {
        return std.mem.find(u8, run.writer.written(), part) != null;
    }

    fn finish(run: *Run, now: u64) void {
        run.sweep.onDone(.{ .tag = job_tag, .result = {} }, now);
        run.sweep.checkInvariants();
    }
};

fn dataRow(backend: *Backend, values: []const ?[]const u8) void {
    assert(values.len == pick_oids.len or values.len == 1);
    var body: [1024]u8 = undefined;
    var at: usize = 2;
    std.mem.writeInt(i16, body[0..2], @intCast(values.len), .big);
    for (values) |value| {
        const length: i32 = if (value) |bytes| @intCast(bytes.len) else -1;
        std.mem.writeInt(i32, body[at..][0..4], length, .big);
        at += 4;
        if (value) |bytes| {
            @memcpy(body[at..][0..bytes.len], bytes);
            at += bytes.len;
        }
    }
    assert(at <= body.len);
    backend.message('D', body[0..at]);
}

fn int(comptime T: type, value: T) [@sizeOf(T)]u8 {
    return std.mem.toBytes(std.mem.nativeToBig(T, value));
}

/// A `Pick` answer: `user`'s head with `marked` alerts up to `newest`, a test waiting or
/// not, the webhook `sealed`, and an alert for each of `ids`.
fn pickAnswer(user: i64, sealed: *const seal.Sealed, marked: i64, newest: i64, testing_flag: i16, ids: []const i64) Backend {
    assert(user > 0 and ids.len <= hook.listed_max);
    assert(sealed.len > 0);
    var backend: Backend = .{};
    backend.head(&pick_oids);
    dataRow(&backend, &.{ &int(i16, 0), &int(i64, user), "Asia/Tokyo", &int(i64, 4), &int(i64, marked), &int(i64, newest), &int(i16, testing_flag), &int(i16, seal.version), &int(i16, sealed.key_id), &sealed.nonce, &sealed.tag, sealed.ciphertextSlice() });
    for (ids) |id| {
        dataRow(&backend, &.{ &int(i16, 1), &int(i64, id), "Ann *Bee*", &int(i64, 90000001), &int(i64, 1_800_003_600), &int(i64, 1_800_000_000), &int(i16, 1), &int(i16, 1), null, null, null, null });
    }
    backend.end("SELECT\x00");
    return backend;
}

fn nobody() Backend {
    var backend: Backend = .{};
    backend.head(&pick_oids);
    backend.end("SELECT 0\x00");
    return backend;
}

fn written(id: ?i64) Backend {
    var backend: Backend = .{};
    backend.head(&.{20});
    if (id) |value| backend.idRow(value);
    backend.end(if (id == null) "UPDATE 0\x00" else "UPDATE 1\x00");
    return backend;
}

test "hook sweep: a post is written from the pick, posted, and its answer written back" {
    var run: Run = .{};
    try run.init();
    try run.begin(1);
    try testing.expect(run.wrote("WITH stale AS (UPDATE alerts SET posting = false"));
    const pick = pickAnswer(test_user, &run.sealed, 2, 12, 0, &.{ 9, 11 });
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&pick));
    // A second pick, for the second slot.
    try testing.expect(run.wrote("WITH stale AS"));
    const none = nobody();
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&none));
    run.finish(2);
    try testing.expectEqual(SlotState.claimed, run.sweep.slots[0].state);
    // The next tick posts it: to the webhook, the name escaped, no mentions.
    run.storage.exchange = null;
    run.sweep.tick(&run.storage, 3);
    try testing.expect(run.storage.exchange == null);
    try testing.expectEqual(@as(u32, 1), run.outgoing.count);
    const request = run.outgoing.requests[0];
    try testing.expect(std.mem.startsWith(u8, request, "POST /api/webhooks/123456789012345678/tok HTTP/1.1\r\n"));
    try testing.expect(std.mem.find(u8, request, "Ann \\\\*Bee\\\\*: Skill queue ends within a day") != null);
    try testing.expect(std.mem.find(u8, request, "more on the page") == null);
    try testing.expect(std.mem.find(u8, request, "\"allowed_mentions\":{\"parse\":[]}") != null);
    // Discord's answer, written at the next look, with what the pick read.
    run.outgoing.answer("HTTP/1.1 204 No Content\r\n\r\n");
    try run.begin(2 + interval_ns);
    try testing.expectEqual(SlotState.answered, run.sweep.slots[0].state);
    try testing.expect(std.mem.allEqual(u8, &run.sweep.slots[0].request, 0));
    try testing.expect(run.wrote("UPDATE alert_hooks SET posted_at = now()"));
    try testing.expect(run.wrote(&int(i64, 12)) and run.wrote(&int(i64, 4)) and run.wrote(&run.sealed.nonce));
    const posted = written(test_user);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&posted));
    try testing.expectEqual(SlotState.free, run.sweep.slots[0].state);
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&none));
    try testing.expectEqual(@as(u64, 1), run.sweep.counts.posted);
    run.finish(3 + interval_ns);
}

test "hook sweep: a test post, one post a person, and a global 429 that stops the picks" {
    var run: Run = .{};
    try run.init();
    try run.begin(1);
    const tested = pickAnswer(test_user, &run.sealed, 2, 8, 1, &.{ 7, 8 });
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&tested));
    // The same person again (their hold ran out): left for later, the job ends.
    const again = pickAnswer(test_user, &run.sealed, 2, 8, 1, &.{});
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&again));
    try testing.expectEqual(SlotState.free, run.sweep.slots[1].state);
    run.finish(2);
    run.sweep.tick(&run.storage, 3);
    try testing.expect(std.mem.find(u8, run.outgoing.requests[0], hook.test_text) != null);
    try testing.expectEqual(@as(i64, 0), run.sweep.slots[0].newest);
    try testing.expect(run.sweep.slots[0].keep);
    run.outgoing.answer("HTTP/1.1 429 Too Many Requests\r\nX-RateLimit-Global: true\r\nRetry-After: 100\r\nContent-Length: 0\r\n\r\n");
    try run.begin(2 + interval_ns);
    try testing.expect(run.wrote("UPDATE alert_hooks SET due_at = now() + $2 * interval '1 second'"));
    try testing.expect(run.wrote(&int(i64, 100)));
    const limited = written(test_user);
    // No pick follows while the app as a whole waits.
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&limited));
    run.finish(3 + interval_ns);
    run.storage.exchange = null;
    run.sweep.tick(&run.storage, 4 + 2 * interval_ns);
    try testing.expect(run.storage.exchange == null);
    try run.begin(3 + interval_ns + 100 * std.time.ns_per_s);
    try testing.expect(run.wrote("WITH stale AS"));
}

test "hook sweep: nothing marked drops; a webhook that doesn't open, and a bad row, wait" {
    var run: Run = .{};
    try run.init();
    try run.begin(1);
    const empty = pickAnswer(test_user, &run.sealed, 0, 0, 0, &.{});
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&empty));
    try testing.expect(run.wrote("UPDATE alert_hooks SET due_at = CASE WHEN marks = $2 AND NOT testing"));
    const dropped = written(test_user);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&dropped));
    // Another person's webhook, sealed for user 5, doesn't open for user 6.
    const other = pickAnswer(6, &run.sealed, 1, 3, 0, &.{3});
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&other));
    try testing.expect(run.wrote("UPDATE alert_hooks SET due_at = now() + interval '3600 seconds'"));
    const held = written(6);
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&held));
    try testing.expectEqual(@as(u64, 1), run.sweep.counts.dropped);
    try testing.expectEqual(@as(u64, 0), run.sweep.counts.gone);
    run.finish(2);
    try testing.expect(!run.sweep.holds(.claimed));
    // An alert newer than the head's newest: the person waits an hour.
    try run.begin(2 + interval_ns);
    const bad = pickAnswer(test_user, &run.sealed, 1, 3, 0, &.{4});
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&bad));
    try testing.expect(run.wrote("UPDATE alert_hooks SET due_at = now() + interval '3600 seconds'"));
    try testing.expectEqual(@as(u64, 2), run.sweep.counts.troubled);
    const held_again = written(test_user);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&held_again));
    // Marked alerts counted but none listed: the head doesn't hold together, and waits.
    const unlisted = pickAnswer(test_user, &run.sealed, 2, 3, 0, &.{});
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&unlisted));
    try testing.expectEqual(@as(u64, 3), run.sweep.counts.troubled);
    // A write that returns another person's row fails the job; its answer stays.
    const wrong = written(9);
    try testing.expectError(error.ExchangeFailed, run.feed(&wrong));
}

test "hook sweep: a lost answer is a failure, and a job that fails leaves its answer for the next" {
    var run: Run = .{};
    try run.init();
    try run.begin(1);
    const pick = pickAnswer(test_user, &run.sealed, 1, 3, 0, &.{3});
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&pick));
    const none = nobody();
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&none));
    run.finish(2);
    // A full pool keeps the post for the next tick.
    run.outgoing.full = true;
    run.sweep.tick(&run.storage, 3);
    try testing.expectEqual(SlotState.claimed, run.sweep.slots[0].state);
    run.outgoing.full = false;
    run.sweep.tick(&run.storage, 4);
    run.outgoing.answer(null);
    try run.begin(2 + interval_ns);
    try testing.expect(run.wrote("WITH h AS (SELECT tries FROM alert_hooks"));
    run.sweep.onDone(.{ .tag = job_tag, .result = error.ConnectionLost }, 3 + interval_ns);
    try testing.expectEqual(SlotState.answered, run.sweep.slots[0].state);
    try run.begin(3 + 2 * interval_ns);
    try testing.expect(run.wrote("WITH h AS (SELECT tries FROM alert_hooks"));
    const failed = written(null);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&failed));
    try testing.expectEqual(@as(u64, 1), run.sweep.counts.changed);
    try testing.expectEqual(SlotState.free, run.sweep.slots[0].state);
}
