//! The alert email sweep (roadmap core 72, second part): once a minute, emails the people
//! whose turn has come their new alerts, through src/alerts/mail.zig's statements.
//!
//! Job:
//!   While serving with email on, once every `alert_mail_interval_ns`, submit one job to
//!   the Postgres driver. It reads the person whose turn came first (`Pick`), and then:
//!   nothing when nobody's has; their marks cleared (`Drop`) when they can't be emailed or
//!   nothing is marked; else the email, written and sealed here, queued (`Queue`). When
//!   `mail_admit` refuses it for a cap or a full queue, the alerts stay marked and the
//!   person waits (`Hold`). So does a person whose rows don't decode, whose address doesn't
//!   open or whose queueing Postgres refuses, with a warning, so one person's trouble never
//!   holds up everyone else's emails. Then the next person, up to `alert_mail_people_max` a
//!   job. A queueing or a drop that finds what it read has changed (an address, a choice,
//!   an alert) changes nothing and ends the job: the next look reads again. A job that
//!   fails (Postgres down, slow, or refusing a read) is tried again after the interval;
//!   each statement stands alone, so a failure between two loses nothing.
//!
//!   The address and the text live only in this job's buffers while it seals, and are
//!   wiped after.
//!
//! Inputs:
//!   The keys and random bytes from the I/O boundary to seal with; the site's origin and
//!   daily cap; the driver's results; the monotonic time; rows read back (untrusted).
//!
//! Outputs:
//!   Driver jobs; counts of what happened; a log line when a job fails.
//!
//! Limits (src/constants.zig): alert_mail_interval_ns, alert_mail_people_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const keys_file = @import("../tokens/keys.zig");
const contact = @import("../users/contact.zig");
const message = @import("../mail/message.zig");
const mail_queue = @import("../mail/queue.zig");
const unsubscribe = @import("../mail/unsubscribe.zig");
const tz = @import("../tz/root.zig");
const mail = @import("mail.zig");

const Keys = keys_file.Keys;
pub const interval_ns: u64 = constants.alert_mail_interval_ns;
pub const people_max: u8 = constants.alert_mail_people_max;

/// The tag the sweep's jobs carry: below 16 bits, so it is never one of the login's.
pub const job_tag: u64 = 0xa1e7;

pub const Error = mail.RowError || mail_queue.RowError || query.Error || io.RandomError || error{
    /// A read returned more rows than its LIMIT, an alert before its head, or a write more
    /// than its one row.
    RowsTooMany,
    /// Postgres refused a statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
    /// The email didn't seal or didn't fit with its link.
    SealFailed,
    /// The person's address didn't open under the key file.
    AddressUnopened,
};

pub const State = enum(u8) { idle, running };
pub const Phase = enum(u8) { pick, queue, drop, hold, done };

/// What happened to each person a job read.
pub const Counts = struct {
    sent: u64 = 0,
    /// Marks cleared: can't be emailed, the address didn't open, or nothing marked.
    dropped: u64 = 0,
    /// `mail_admit` refused: the alerts wait.
    held: u64 = 0,
    /// The queueing or the drop found what it read had changed.
    changed: u64 = 0,
    /// Rows that didn't decode, an address that didn't open, or a refused queueing: held.
    troubled: u64 = 0,
    failed: u64 = 0,
};

pub fn Sweep(comptime IO: type) type {
    return struct {
        const Self = @This();
        const Storage = driver.Driver(IO);

        io: *IO,
        keys: *const Keys,
        origin: []const u8,
        day_cap: u32,
        state: State = .idle,
        next_at: u64,
        phase: Phase = .done,
        query: query.Query = undefined,
        /// The person being emailed this job, and the alerts read for them.
        headed: bool = false,
        person: mail.Person = undefined,
        listed: [mail.listed_max]mail.Listed = undefined,
        listed_count: u32 = 0,
        /// People this job has read.
        people: u8 = 0,
        /// The queueing returned its row.
        queued: bool = false,
        sealed: message.Sealed = undefined,
        zone: tz.Zone = undefined,
        /// What went wrong with the person read: they wait, and the job goes on.
        trouble: ?Error = null,
        failure: ?Error = null,
        sqlstate: ?[5]u8 = null,
        counts: Counts = .{},

        /// Sets up the sweep in place: it is too large to copy.
        pub fn init(self: *Self, io_instance: *IO, keys: *const Keys, origin: []const u8, day_cap: u32, now: u64) void {
            assert(keys.count >= 1 and std.mem.startsWith(u8, origin, "https://"));
            assert(day_cap >= 1 and day_cap <= constants.mail_daily_limit);
            self.* = .{ .io = io_instance, .keys = keys, .origin = origin, .day_cap = day_cap, .next_at = now };
        }

        /// Submits a job once its time has come. `storage` is the driver, or a test's
        /// stand-in for it with the same `stopping` and `submit`.
        pub fn tick(self: *Self, storage: anytype, now: u64) void {
            assert(self.state != .idle or self.phase == .done);
            assert(self.day_cap >= 1);
            if (self.state != .idle or storage.stopping or now < self.next_at) return;
            self.people = 0;
            self.startPerson();
            storage.submit(job_tag, .{ .context = self, .start = start, .receive = receive }, now) catch |err| {
                // Only a full line refuses a job: try again after the interval.
                assert(err == error.QueueFull);
                self.phase = .done;
                self.next_at = now + interval_ns;
                return;
            };
            self.state = .running;
        }

        /// Takes the job's end: the next look is an interval on, whatever happened.
        pub fn onDone(self: *Self, done: driver.Done, now: u64) void {
            assert(done.tag == job_tag);
            assert(self.state == .running);
            self.state = .idle;
            self.phase = .done;
            self.next_at = now + interval_ns;
            std.crypto.secureZero(u8, std.mem.asBytes(&self.sealed));
            if (done.result) |_| {} else |err| {
                self.counts.failed += 1;
                if (err == error.ExchangeFailed) std.log.warn("alert emails: a job failed: {t}", .{self.failure.?});
            }
            assert(self.next_at > now);
        }

        fn startPerson(self: *Self) void {
            assert(self.people < people_max);
            assert(self.state != .running or self.phase != .pick);
            self.phase = .pick;
            self.headed = false;
            self.person.user = 0;
            self.trouble = null;
            self.listed_count = 0;
            self.queued = false;
            self.failure = null;
            self.sqlstate = null;
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.phase == .pick and self.state == .running);
            assert(self.people == 0);
            self.query = query.startExtended(writer, mail.Pick, &.{}) catch |err| return self.fail(err);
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
            assert(self.listed_count <= mail.listed_max);
            if (self.phase != .pick) {
                // Each write returns its one row at most.
                if (self.queued) return error.RowsTooMany;
                if (self.phase == .queue) _ = try mail_queue.decodeClaimedId(try row.field());
                self.queued = true;
                return;
            }
            const shape = try mail.decodeShape(try row.field());
            // Once in trouble, the rest of the person's rows are passed over.
            if (self.trouble != null and shape == 1) return;
            if (shape == 0) {
                if (self.headed) return error.RowsTooMany;
                try mail.decodePerson(&self.person, row);
                self.headed = true;
                return;
            }
            if (!self.headed or self.listed_count == mail.listed_max) return error.RowsTooMany;
            const previous = if (self.listed_count == 0) 0 else self.listed[self.listed_count - 1].id;
            try mail.decodeListed(&self.listed[self.listed_count], row, previous, &self.person);
            self.listed_count += 1;
        }

        /// A statement ended: start the next, or end the job.
        fn advance(self: *Self, outcome: query.Outcome, writer: *wire.Writer) Error!driver.Exchange.Step {
            assert(self.phase != .done);
            assert(self.listed_count <= mail.listed_max);
            if (outcome.sqlstate) |sqlstate| {
                self.sqlstate = sqlstate;
                if (self.phase != .queue) return error.QueryRefused;
                const refused = mail_queue.refusal(sqlstate);
                if (refused == null or refused.? == .isolation) return self.hold(error.QueryRefused, writer);
                self.counts.held += 1;
                self.sqlstate = null;
                return self.startWrite(.hold, writer);
            }
            switch (self.phase) {
                .pick => {
                    if (self.trouble) |err| return self.hold(err, writer);
                    if (!self.headed) return self.end();
                    if (self.listed_count > self.person.marked) return self.hold(error.RowsTooMany, writer);
                    if (self.person.address == null or self.listed_count == 0) return self.drop(writer);
                    self.sealEmail() catch |err| switch (err) {
                        error.RandomUnavailable => return err,
                        else => return self.hold(err, writer),
                    };
                    return self.startWrite(.queue, writer);
                },
                .queue => {
                    if (!self.queued) {
                        // What was read changed: the next look reads again.
                        self.counts.changed += 1;
                        return self.end();
                    }
                    self.counts.sent += 1;
                },
                .drop => if (!self.queued) {
                    // The address changed since the read: the next look reads again.
                    self.counts.changed += 1;
                    return self.end();
                },
                .hold => {},
                .done => unreachable,
            }
            self.people += 1;
            if (self.people == people_max) return self.end();
            self.startPerson();
            self.query = try query.startExtended(writer, mail.Pick, &.{});
            return .pending;
        }

        /// Something about the person read went wrong: they wait `alert_mail_gap_s`, with a
        /// warning, and the job goes on with the next.
        fn hold(self: *Self, err: Error, writer: *wire.Writer) Error!driver.Exchange.Step {
            assert(self.person.user > 0);
            assert(self.phase == .pick or self.phase == .queue);
            std.log.warn("alert emails: user {d} waits an hour: {t}", .{ self.person.user, err });
            self.counts.troubled += 1;
            self.sqlstate = null;
            return self.startWrite(.hold, writer);
        }

        fn drop(self: *Self, writer: *wire.Writer) Error!driver.Exchange.Step {
            assert(self.phase == .pick and self.headed);
            assert(self.listed_count <= self.person.marked);
            self.counts.dropped += 1;
            return self.startWrite(.drop, writer);
        }

        fn startWrite(self: *Self, phase: Phase, writer: *wire.Writer) Error!driver.Exchange.Step {
            assert(phase == .queue or phase == .drop or phase == .hold);
            assert(self.person.user > 0 and (self.headed or phase == .hold));
            self.phase = phase;
            self.queued = false;
            const user: i64 = @intCast(self.person.user);
            self.query = try switch (phase) {
                .queue => self.startQueue(writer),
                .drop => query.startExtended(writer, mail.Drop, &.{
                    .{ .int8 = user },
                    .{ .int8 = self.person.newest },
                    .{ .int8 = self.person.marks },
                    if (self.person.address) |*address| .{ .bytea = &address.nonce } else null,
                }),
                .hold => query.startExtended(writer, mail.Hold, &.{.{ .int8 = user }}),
                .pick, .done => unreachable,
            };
            return .pending;
        }

        fn startQueue(self: *Self, writer: *wire.Writer) query.Error!query.Query {
            const address = &self.person.address.?;
            assert(self.sealed.len > 0 and self.listed_count > 0);
            const insert = mail_queue.insertParameters(&.{ .user_id = self.person.user, .kind = .alerts, .day_cap = self.day_cap, .sealed = &self.sealed });
            const read: [4]?query.Value = .{
                .{ .int8 = self.person.newest },
                .{ .int8 = self.person.marked },
                .{ .int8 = self.person.marks },
                .{ .bytea = &address.nonce },
            };
            const parameters: mail.Queue.Parameters = insert ++ read;
            assert(self.person.newest >= self.listed[self.listed_count - 1].id);
            return query.startExtended(writer, mail.Queue, &parameters);
        }

        /// Opens the person's address and seals their email into `sealed`.
        fn sealEmail(self: *Self) Error!void {
            assert(self.phase == .pick and self.listed_count > 0);
            assert(self.person.address != null);
            var address: contact.Address = .{};
            defer address.wipe();
            var text: [mail.text_size_max]u8 = undefined;
            defer std.crypto.secureZero(u8, &text);
            var whole: [mail.mail_text_size_max]u8 = undefined;
            defer std.crypto.secureZero(u8, &whole);
            contact.openAddress(self.keys, &self.person.address.?, self.person.user, &address) catch return error.AddressUnopened;
            const name = self.person.timezone.slice();
            const zoned = name.len > 0 and (if (tz.load(name, &self.zone)) |_| true else |_| false);
            const body = mail.writeText(&text, self.origin, &self.person, if (zoned) &self.zone else null, self.listed[0..self.listed_count]);
            // Sized to fit above; were it not to, nothing is sent rather than an email without its link.
            const linked = unsubscribe.withLink(&whole, body, self.keys, self.origin, self.person.user, .alerts) orelse return error.SealFailed;
            const email: message.Message = .{ .recipient = address.slice(), .subject = mail.subject, .text = linked };
            message.sealMessage(IO, self.io, self.keys, .alerts, self.person.user, &email, &self.sealed) catch |err| switch (err) {
                error.RandomUnavailable => return error.RandomUnavailable,
                else => return error.SealFailed,
            };
            assert(self.sealed.len > 0);
        }

        fn end(self: *Self) driver.Exchange.Step {
            assert(self.phase != .done);
            assert(self.people <= people_max);
            self.phase = .done;
            return .{ .done = .idle };
        }

        fn fail(self: *Self, err: Error) error{ExchangeFailed} {
            assert(self.failure == null);
            assert(self.phase != .done);
            self.failure = err;
            return error.ExchangeFailed;
        }
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const seal = @import("../tokens/seal.zig");
const Backend = @import("../tokens/test_backend.zig").Backend;

const TestRandom = struct {
    prng: std.Random.DefaultPrng = .init(0xa1e7),
    refused: bool = false,

    pub fn randomBytes(self: *TestRandom, buffer: []u8) io.RandomError!void {
        assert(buffer.len > 0);
        if (self.refused) return error.RandomUnavailable;
        self.prng.random().bytes(buffer);
    }
};

/// Takes the one job a test's sweep submits, or refuses it as a full line.
const TestStorage = struct {
    stopping: bool = false,
    full: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(self: *TestStorage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == job_tag and now > 0);
        if (self.full) return error.QueueFull;
        assert(self.exchange == null);
        self.exchange = exchange;
    }
};

const TestSweep = Sweep(TestRandom);
const test_user: i64 = 5;
const test_origin = "https://auth.example.org";
const pick_oids = [_]i32{ 21, 20, 25, 20, 20, 20, 21, 21, 17, 17, 17 };

const Run = struct {
    random: TestRandom = .{},
    keys: Keys = undefined,
    sweep: TestSweep = undefined,
    storage: TestStorage = .{},
    buffer: [8192]u8 = undefined,
    writer: wire.Writer = undefined,
    exchange: driver.Exchange = undefined,

    fn init(run: *Run) !void {
        const file = keys_file.testFile(1, 1);
        try Keys.parse(&file, &run.keys);
        run.sweep.init(&run.random, &run.keys, test_origin, 300, 1);
    }

    /// Ticks at `now` and starts the job: its first statement is in `writer`.
    fn begin(run: *Run, now: u64) !void {
        run.storage.exchange = null;
        run.sweep.tick(&run.storage, now);
        run.exchange = run.storage.exchange.?;
        run.writer = .init(&run.buffer);
        try run.exchange.start(run.exchange.context, &run.writer);
        try testing.expect(std.mem.find(u8, run.writer.written(), "WITH stale AS (UPDATE alerts SET mailing = false") != null);
    }

    /// Feeds `backend` and returns the step; the statement it starts is in `writer`.
    fn feed(run: *Run, backend: *const Backend) error{ExchangeFailed}!driver.Exchange.Step {
        run.writer = .init(&run.buffer);
        return backend.feed(run.exchange.context, run.exchange.receive, &run.writer);
    }

    fn wrote(run: *const Run, part: []const u8) bool {
        return std.mem.find(u8, run.writer.written(), part) != null;
    }
};

fn dataRow(backend: *Backend, values: []const ?[]const u8) void {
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
    backend.message('D', body[0..at]);
}

fn int(comptime T: type, value: T) [@sizeOf(T)]u8 {
    return std.mem.toBytes(std.mem.nativeToBig(T, value));
}

/// A `Pick` answer: `test_user`'s head with `marked` alerts up to `newest`, their address when
/// given, and an alert for each of `ids`, oldest first.
fn pickAnswer(address: ?*const seal.Sealed, marked: i64, newest: i64, ids: []const i64) Backend {
    var backend: Backend = .{};
    backend.head(&pick_oids);
    const version = int(i16, seal.version);
    const key = if (address) |sealed| int(i16, sealed.key_id) else int(i16, 0);
    if (address) |sealed| {
        dataRow(&backend, &.{ &int(i16, 0), &int(i64, test_user), "Asia/Tokyo", &int(i64, 4), &int(i64, marked), &int(i64, newest), &version, &key, &sealed.nonce, &sealed.tag, sealed.ciphertextSlice() });
    } else {
        dataRow(&backend, &.{ &int(i16, 0), &int(i64, test_user), null, &int(i64, 4), &int(i64, marked), &int(i64, newest), null, null, null, null, null });
    }
    for (ids) |id| {
        dataRow(&backend, &.{ &int(i16, 1), &int(i64, id), "Ann <Bee>", &int(i64, 90000001), &int(i64, 1_800_003_600), &int(i64, 1_800_000_000), &int(i16, 1), &int(i16, 1), null, null, null });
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

/// A write's answer: its one row of an ID, or none.
fn written(id: ?i64) Backend {
    var backend: Backend = .{};
    backend.head(&.{20});
    if (id) |value| backend.idRow(value);
    backend.end(if (id == null) "UPDATE 0\x00" else "UPDATE 1\x00");
    return backend;
}

fn refusedAnswer(comptime sqlstate: *const [5]u8) Backend {
    var backend: Backend = .{};
    backend.message('1', "");
    backend.message('2', "");
    backend.message('E', "SERROR\x00C" ++ sqlstate ++ "\x00Mrefused\x00\x00");
    backend.message('Z', "I");
    return backend;
}

fn sealedAddress(run: *Run, owner: i64) !seal.Sealed {
    var sealed: seal.Sealed = undefined;
    try seal.seal(TestRandom, &run.random, &run.keys, .contact_address, @intCast(owner), "pilot@example.org", &sealed);
    return sealed;
}

test "alert mail sweep: nobody's turn ends the job, and the next look is an interval on" {
    var run: Run = .{};
    try run.init();
    try run.begin(1);
    try testing.expectEqual(State.running, run.sweep.state);
    // Not again while it runs.
    run.sweep.tick(&run.storage, 2);
    const none = nobody();
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&none));
    run.sweep.onDone(.{ .tag = job_tag, .result = {} }, 2);
    try testing.expectEqual(@as(u64, 2 + interval_ns), run.sweep.next_at);
    run.storage.exchange = null;
    run.sweep.tick(&run.storage, 1 + interval_ns);
    try testing.expect(run.storage.exchange == null);
    // A full line or a stopping driver submits nothing.
    run.storage.full = true;
    run.sweep.tick(&run.storage, 2 + interval_ns);
    try testing.expectEqual(State.idle, run.sweep.state);
    try testing.expectEqual(@as(u64, 2 + 2 * interval_ns), run.sweep.next_at);
    run.storage.full = false;
    run.storage.stopping = true;
    run.sweep.tick(&run.storage, 2 + 2 * interval_ns);
    try testing.expect(run.storage.exchange == null);
}

test "alert mail sweep: an email is sealed to the person, queued with what was read, and the next person read" {
    var run: Run = .{};
    try run.init();
    const address = try sealedAddress(&run, test_user);
    try run.begin(1);
    const pick = pickAnswer(&address, 3, 12, &.{ 9, 11 });
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&pick));
    try testing.expect(run.wrote("WITH ok AS (SELECT u.id FROM users u JOIN contact_addresses c"));
    // The newest read, the count marked and the marks counted bound what it unmarks.
    try testing.expect(run.wrote(&int(i64, 12)) and run.wrote(&int(i64, 3)) and run.wrote(&int(i64, 4)));
    try testing.expect(run.wrote(&address.nonce));
    const sealed = &run.sweep.sealed;
    const stored: seal.Stored = .{ .version = seal.version, .key_id = sealed.key_id, .nonce = &sealed.nonce, .tag = &sealed.tag, .ciphertext = sealed.ciphertextSlice() };
    var plain: [message.size_max]u8 = undefined;
    const opened = try message.openMessage(&run.keys, stored, .alerts, @intCast(test_user), &plain);
    try testing.expectEqualStrings("pilot@example.org", opened.recipient);
    try testing.expectEqualStrings(mail.subject, opened.subject);
    try testing.expect(std.mem.find(u8, opened.text, "Times are in Asia/Tokyo.\n\n2027-01-15 17:00  Ann <Bee>: Skill queue ends within a day, at 2027-01-15 18:00\n") != null);
    try testing.expect(std.mem.find(u8, opened.text, "And 1 more on the page.") != null);
    try testing.expect(std.mem.find(u8, opened.text, test_origin ++ "/unsubscribe?u=5&t=alerts&") != null);
    // Not as another kind of email, nor for another person.
    try testing.expectError(error.AuthenticationFailed, message.openMessage(&run.keys, stored, .checkin, @intCast(test_user), &plain));
    const queued = written(77);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&queued));
    try testing.expect(run.wrote("WITH stale AS"));
    const none = nobody();
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&none));
    try testing.expectEqual(@as(u64, 1), run.sweep.counts.sent);
    run.sweep.onDone(.{ .tag = job_tag, .result = {} }, 2);
    try testing.expect(std.mem.allEqual(u8, &run.sweep.sealed.ciphertext, 0));
}

test "alert mail sweep: no address or nothing marked clears the marks, an address that doesn't open waits" {
    var run: Run = .{};
    try run.init();
    try run.begin(1);
    const unmailable = pickAnswer(null, 2, 9, &.{ 8, 9 });
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&unmailable));
    try testing.expect(run.wrote("WITH still AS (SELECT 1 WHERE (SELECT c.confirmed_nonce FROM contact_addresses c"));
    try testing.expect(run.wrote(&int(i64, 9)) and run.wrote(&int(i64, 4)));
    const dropped = written(test_user);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&dropped));
    // Sealed for someone else: it doesn't open as theirs, and they wait an hour.
    const other = try sealedAddress(&run, test_user + 1);
    const unopened = pickAnswer(&other, 1, 9, &.{9});
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&unopened));
    try testing.expect(run.wrote("UPDATE users SET alert_mail_due = now() + interval '3600 seconds'"));
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&dropped));
    try testing.expectEqual(@as(u64, 1), run.sweep.counts.troubled);
    // Nothing marked, with an address: the drop names the address read.
    const address = try sealedAddress(&run, test_user);
    const empty = pickAnswer(&address, 0, 0, &.{});
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&empty));
    try testing.expect(run.wrote("WITH still AS") and run.wrote(&address.nonce));
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&dropped));
    const none = nobody();
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&none));
    try testing.expectEqual(@as(u64, 2), run.sweep.counts.dropped);
    try testing.expectEqual(@as(u64, 0), run.sweep.counts.sent);
    run.sweep.onDone(.{ .tag = job_tag, .result = {} }, 2);
    // An address that came since the read: the drop changes nothing, and the job ends.
    try run.begin(2 + interval_ns);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&unmailable));
    const unchanged = written(null);
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&unchanged));
    try testing.expectEqual(@as(u64, 1), run.sweep.counts.changed);
}

test "alert mail sweep: a cap holds the alerts, a change ends the job, another refusal holds the person, a refused read fails" {
    var run: Run = .{};
    try run.init();
    const address = try sealedAddress(&run, test_user);
    try run.begin(1);
    const pick = pickAnswer(&address, 1, 9, &.{9});
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&pick));
    const capped = refusedAnswer(mail_queue.person_cap_sqlstate);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&capped));
    try testing.expect(run.wrote("UPDATE users SET alert_mail_due = now() + interval '3600 seconds' WHERE id = $1"));
    const held = written(test_user);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&held));
    try testing.expectEqual(@as(u64, 1), run.sweep.counts.held);
    // What was read changed: no row, and no next person this job.
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&pick));
    const unchanged = written(null);
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&unchanged));
    try testing.expectEqual(@as(u64, 1), run.sweep.counts.changed);
    run.sweep.onDone(.{ .tag = job_tag, .result = {} }, 2);
    // Another refusal of the queueing holds the person, and the job goes on.
    try run.begin(2 + interval_ns);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&pick));
    const isolation = refusedAnswer(mail_queue.isolation_sqlstate);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&isolation));
    try testing.expect(run.wrote("UPDATE users SET alert_mail_due = now() + interval '3600 seconds'"));
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&held));
    try testing.expectEqual(@as(u64, 1), run.sweep.counts.troubled);
    const none = nobody();
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&none));
    run.sweep.onDone(.{ .tag = job_tag, .result = {} }, 3 + interval_ns);
    // A refused read fails the job: it names nobody to hold.
    try run.begin(3 + 2 * interval_ns);
    const down = refusedAnswer(mail_queue.full_sqlstate);
    try testing.expectError(error.ExchangeFailed, run.feed(&down));
    try testing.expectEqual(@as(?Error, error.QueryRefused), run.sweep.failure);
    run.sweep.onDone(.{ .tag = job_tag, .result = error.ExchangeFailed }, 4 + 2 * interval_ns);
    try testing.expectEqual(@as(u64, 1), run.sweep.counts.failed);
    try testing.expectEqual(State.idle, run.sweep.state);
}

test "alert mail sweep: a person's rows out of shape hold them alone, and a job reads at most its share of people" {
    var run: Run = .{};
    try run.init();
    try run.begin(1);
    // An alert newer than the newest the head counted: that person waits, the job goes on.
    const past = pickAnswer(null, 1, 8, &.{9});
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&past));
    try testing.expect(run.wrote("UPDATE users SET alert_mail_due = now() + interval '3600 seconds'"));
    try testing.expectEqual(@as(?Error, error.RowInvalid), run.sweep.trouble);
    const held = written(test_user);
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&held));
    // More alerts than counted.
    const more = pickAnswer(null, 1, 9, &.{ 8, 9 });
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&more));
    try testing.expect(run.wrote("UPDATE users SET alert_mail_due = now() + interval '3600 seconds'"));
    try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&held));
    try testing.expectEqual(@as(u64, 2), run.sweep.counts.troubled);
    // An alert before any head names nobody: the job fails.
    var headless: Backend = .{};
    headless.head(&pick_oids);
    dataRow(&headless, &.{ &int(i16, 1), &int(i64, 9), "Ann", &int(i64, 90000001), null, &int(i64, 1), &int(i16, 1), &int(i16, 2), null, null, null });
    headless.end("SELECT\x00");
    try testing.expectError(error.ExchangeFailed, run.feed(&headless));
    try testing.expectEqual(@as(?Error, error.RowsTooMany), run.sweep.failure);
    run.sweep.onDone(.{ .tag = job_tag, .result = error.ExchangeFailed }, 3 + interval_ns);
    try run.begin(3 + 2 * interval_ns);
    const unmailable = pickAnswer(null, 1, 9, &.{9});
    const dropped = written(test_user);
    for (0..people_max) |index| {
        try testing.expectEqual(driver.Exchange.Step.pending, try run.feed(&unmailable));
        const step = try run.feed(&dropped);
        if (index + 1 < people_max) try testing.expectEqual(driver.Exchange.Step.pending, step) else try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, step);
    }
    try testing.expectEqual(@as(u64, people_max), run.sweep.counts.dropped);
}

test "alert mail sweep: no random bytes fails the job before anything is queued" {
    var run: Run = .{};
    try run.init();
    const address = try sealedAddress(&run, test_user);
    try run.begin(1);
    run.random.refused = true;
    const pick = pickAnswer(&address, 1, 9, &.{9});
    try testing.expectError(error.ExchangeFailed, run.feed(&pick));
    try testing.expectEqual(@as(?Error, error.RandomUnavailable), run.sweep.failure);
    try testing.expect(!run.wrote("WITH ok AS"));
}
