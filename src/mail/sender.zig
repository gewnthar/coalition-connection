//! The mail sweep (roadmap core 65): sends queued messages through the outgoing pool, a
//! few at a time, and writes back what became of each.
//!
//! Job:
//!   Once every `mail_sweep_interval_ns`, submit one job to the Postgres driver. The job
//!   first writes back every answer taken since the last one (`Sent` deletes the row and
//!   counts it for the day, `Drop` deletes it, `Wait` makes it wait an hour), then drops
//!   rows past their give-up time (`Expire`), then claims as many due rows as there are
//!   free request slots (`Claim`), unless sending is paused. Once the job ends, each
//!   claimed row's message is opened, written as a Brevo request (brevo.zig), and handed to
//!   the outgoing pool; the plaintext is wiped as soon as the request is written, and the
//!   request and the reply as soon as the answer is read.
//!
//!   The claim already counted the try and scheduled the next one, so a request that gets
//!   no answer, 429 or 5xx needs no write: the row comes due again by itself. A send that
//!   succeeds just before the app stops is claimed again after its retry wait, within the
//!   idempotency key's fifteen minutes, with the same key, and Brevo's answer naming the
//!   duplicate counts as sent. A 401 or 403 pauses claiming for `mail_wait_seconds` and
//!   logs that the key is refused. A job that fails (Postgres down, slow or refusing) is
//!   tried again after the interval, with its answers still to write.
//!
//!   At most `mail_requests_max` requests are out at once, so a slow mail service holds at
//!   most that many of the pool's workers, which logins share. Log lines name a message's
//!   kind, an HTTP status and an error's name, never an address, a subject or a text.
//!
//! Inputs:
//!   The keys and the Brevo settings; the outgoing pool's mail results; the driver's
//!   results; rows read back (untrusted, parsed with named errors); the monotonic time.
//!
//! Outputs:
//!   Driver jobs and mail requests; log lines; `counts`.
//!
//! Limits (src/constants.zig):
//!   mail_requests_max, mail_sweep_interval_ns, mail_wait_seconds,
//!   mail_request_size_max, mail_reply_size_max, mail_message_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const tls = @import("../net/tls.zig");
const seal = @import("../tokens/seal.zig");
const Keys = @import("../tokens/keys.zig").Keys;
const unsubscribe = @import("unsubscribe.zig");
const message = @import("message.zig");
const queue = @import("queue.zig");
const brevo = @import("brevo.zig");

pub const requests_max: u32 = constants.mail_requests_max;
pub const interval_ns: u64 = constants.mail_sweep_interval_ns;
pub const pause_ns: u64 = @as(u64, constants.mail_wait_seconds) * std.time.ns_per_s;

/// The tag the sweep's jobs carry: below 16 bits, so it is never one of the login's, and
/// not the token sweep's.
pub const job_tag: u64 = 0x3a11;

comptime {
    assert(job_tag != @import("../tokens/sweep.zig").job_tag);
    assert(job_tag < 1 << 16);
    assert(requests_max >= 1 and requests_max <= 8);
}

/// One request slot's request and reply. Startup memory: the memory table's row.
pub const Buffers = struct {
    request: [brevo.request_size_max]u8,
    reply: [brevo.reply_size_max]u8,
};

pub const Error = queue.RowError || query.Error || error{
    /// A read returned more rows than its LIMIT, or a write more than its one row.
    RowsTooMany,
    /// Postgres refused a statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

const SlotState = enum(u8) {
    free,
    /// Claimed by the running job: sent once the job ends well.
    claimed,
    /// With the outgoing pool.
    sending,
    /// Answered, with an outcome still to write back.
    answered,
    /// Its outcome is being written back by the running job.
    writing,
};

const Slot = struct {
    state: SlotState = .free,
    row_id: u64 = 0,
    kind: message.Kind = .contact_confirm,
    outcome: brevo.Outcome = .retry,
};

/// A claimed row, copied out of the driver's buffer, until it is sent.
const Row = struct {
    user_id: u64,
    key: [queue.uuid_text_length]u8,
    version: u8,
    key_id: u8,
    nonce: [seal.nonce_length]u8,
    tag: [seal.tag_length]u8,
    ciphertext: [message.size_max]u8,
    len: u16,
    /// Null for a message with no topic; one with a topic carries its unsubscribe link.
    topic: ?unsubscribe.Topic,

    fn stored(row: *const Row) seal.Stored {
        assert(row.len > 0 and row.len <= message.size_max);
        assert(row.user_id > 0);
        return .{ .version = row.version, .key_id = row.key_id, .nonce = &row.nonce, .tag = &row.tag, .ciphertext = row.ciphertext[0..row.len] };
    }
};

const Phase = enum(u8) { writes, expire, claim, done };

pub const Counts = struct {
    sent: u64 = 0,
    dropped: u64 = 0,
    waited: u64 = 0,
    retried: u64 = 0,
    expired: u64 = 0,
    unopened: u64 = 0,
    pool_full: u64 = 0,
    jobs_failed: u64 = 0,
};

pub fn Sender(comptime IO: type, comptime Outgoing: type) type {
    return struct {
        const Self = @This();
        const Storage = driver.Driver(IO);

        keys: *const Keys,
        settings: *const brevo.Settings,
        /// The site's origin ("https://host"), which unsubscribe links are written for.
        origin: []const u8,
        day_cap: u32,
        outgoing: *Outgoing,
        buffers: *[requests_max]Buffers,
        slots: [requests_max]Slot,
        rows: [requests_max]Row,
        /// The opened message, wiped as soon as its request is written.
        plain: [message.size_max]u8,
        /// A message with a topic's text with its unsubscribe footer, until its request
        /// is written.
        linked: [brevo.text_size_max]u8,
        running: bool,
        next_at: u64,
        /// Claiming waits until this time after the service refused the key.
        paused_until: u64,
        phase: Phase,
        query: query.Query,
        write_index: u32,
        claim_limit: u32,
        claimed: u32,
        /// Each slot's row while the job runs (0 for a free slot), which `Expire` and
        /// `Claim` leave alone, and the requests still out.
        held: [requests_max]u64,
        sending: u32,
        failure: ?Error,
        sqlstate: ?[5]u8,
        counts: Counts,

        pub fn init(
            keys: *const Keys,
            settings: *const brevo.Settings,
            origin: []const u8,
            day_cap: u32,
            outgoing: *Outgoing,
            buffers: *[requests_max]Buffers,
            now: u64,
        ) Self {
            assert(keys.count >= 1);
            assert(day_cap >= 1 and day_cap <= constants.mail_daily_limit);
            assert(std.mem.startsWith(u8, origin, "https://") and origin.len <= constants.sso_callback_url_size_max);
            return .{
                .keys = keys,
                .settings = settings,
                .origin = origin,
                .day_cap = day_cap,
                .outgoing = outgoing,
                .buffers = buffers,
                .slots = @splat(.{}),
                .rows = undefined,
                .plain = @splat(0),
                .linked = @splat(0),
                .running = false,
                .next_at = now,
                .paused_until = 0,
                .phase = .done,
                .query = undefined,
                .write_index = 0,
                .claim_limit = 0,
                .claimed = 0,
                .held = @splat(0),
                .sending = 0,
                .failure = null,
                .sqlstate = null,
                .counts = .{},
            };
        }

        /// Takes the mail results waiting, then submits the next job once its time has
        /// come. `storage` is the driver, or a test's stand-in with `stopping` and `submit`.
        pub fn tick(self: *Self, storage: anytype, now: u64) void {
            assert(self.phase == .done or self.running);
            assert(self.running or !self.holds(.claimed));
            var taken: u32 = 0;
            while (taken < requests_max) : (taken += 1) {
                const done = self.outgoing.nextMailDone() orelse break;
                self.onAnswer(done, now);
            }
            if (self.running or storage.stopping or now < self.next_at) return;
            self.prepareJob(now);
            storage.submit(job_tag, .{ .context = self, .start = start, .receive = receive }, now) catch |err| {
                // Only a full line refuses a job: try again after the interval.
                assert(err == error.QueueFull);
                self.unprepareJob();
                self.next_at = now + interval_ns;
                return;
            };
            self.running = true;
        }

        /// Takes the job's result: sends what it claimed, or keeps the answers to write.
        pub fn onDone(self: *Self, done: driver.Done, now: u64) void {
            assert(done.tag == job_tag);
            assert(self.running);
            // A job ends well only once its last statement has ended.
            const ended_well = if (done.result) |_| true else |_| false;
            assert(!ended_well or self.phase == .done);
            self.running = false;
            self.phase = .done;
            self.next_at = now + interval_ns;
            if (done.result) |_| {
                for (&self.slots, 0..) |*slot, index| switch (slot.state) {
                    .writing => slot.state = .free,
                    .claimed => self.send(@intCast(index)),
                    else => {},
                };
            } else |err| {
                self.counts.jobs_failed += 1;
                self.unprepareJob();
                if (err == error.ExchangeFailed) {
                    std.log.warn("mail sweep: job failed: {t}", .{self.failure.?});
                }
            }
            assert(!self.holds(.claimed) and !self.holds(.writing));
        }

        fn holds(self: *const Self, state: SlotState) bool {
            assert(self.slots.len == requests_max);
            for (self.slots) |slot| {
                if (slot.state == state) return true;
            }
            return false;
        }

        /// Marks the answers to write and how many rows to claim, and notes the rows the
        /// sweep holds and the sends still out, which the job's statements leave alone.
        fn prepareJob(self: *Self, now: u64) void {
            assert(!self.running);
            assert(!self.holds(.claimed) and !self.holds(.writing));
            var free: u32 = 0;
            self.sending = 0;
            for (&self.slots, 0..) |*slot, index| {
                switch (slot.state) {
                    .answered => slot.state = .writing,
                    .free => free += 1,
                    .sending => self.sending += 1,
                    .claimed, .writing => unreachable,
                }
                self.held[index] = if (slot.state == .free) 0 else slot.row_id;
            }
            self.claim_limit = if (now < self.paused_until) 0 else free;
            self.phase = .writes;
            self.write_index = 0;
            self.claimed = 0;
            self.failure = null;
            self.sqlstate = null;
        }

        /// Undoes a job that didn't run or failed: its answers wait to be written again,
        /// and the rows it claimed stay with Postgres until their next try.
        fn unprepareJob(self: *Self) void {
            assert(!self.running);
            assert(self.claimed <= self.claim_limit);
            for (&self.slots) |*slot| switch (slot.state) {
                .writing => slot.state = .answered,
                .claimed => {
                    slot.state = .free;
                    std.crypto.secureZero(u8, std.mem.asBytes(&self.rows));
                },
                else => {},
            };
            self.phase = .done;
        }

        /// Opens the claimed row in `index`, writes its request, and hands it to the pool.
        fn send(self: *Self, index: u32) void {
            const slot = &self.slots[index];
            const row = &self.rows[index];
            assert(slot.state == .claimed);
            defer std.crypto.secureZero(u8, std.mem.asBytes(row));
            const opened = message.openMessage(self.keys, row.stored(), slot.kind, row.user_id, &self.plain) catch |err| {
                std.log.warn("mail sweep: a kind {d} message doesn't open: {t}; dropping it", .{ @backingInt(slot.kind), err });
                self.counts.unopened += 1;
                slot.* = .{ .state = .answered, .row_id = slot.row_id, .kind = slot.kind, .outcome = .drop };
                return;
            };
            const buffers = &self.buffers[index];
            // A message with a topic carries its link in its text and in its headers.
            var url_buffer: [unsubscribe.url_size_max]u8 = undefined;
            var mail = opened;
            var url: ?[]const u8 = null;
            if (row.topic) |topic| {
                url = unsubscribe.writeUrl(&url_buffer, self.keys, self.origin, row.user_id, topic);
                mail.text = unsubscribe.withLink(&self.linked, opened.text, self.keys, self.origin, row.user_id, topic).?;
            }
            const len = brevo.writeRequest(self.settings, &mail, &row.key, url, &buffers.request);
            std.crypto.secureZero(u8, &self.plain);
            std.crypto.secureZero(u8, &self.linked);
            const request: tls.Request = .{ .host = .brevo, .bytes = buffers.request[0..len], .response = &buffers.reply };
            self.outgoing.submitMail(index, request) catch |err| {
                assert(err == error.PoolFull);
                std.crypto.secureZero(u8, buffers.request[0..len]);
                self.counts.pool_full += 1;
                slot.state = .free;
                return;
            };
            slot.state = .sending;
            assert(len > 0 and len <= brevo.request_size_max);
        }

        fn onAnswer(self: *Self, done: tls_done, now: u64) void {
            assert(done.tag < requests_max);
            const slot = &self.slots[@intCast(done.tag)];
            assert(slot.state == .sending);
            const buffers = &self.buffers[@intCast(done.tag)];
            const answer = brevo.classify(done.result, &buffers.reply);
            std.crypto.secureZero(u8, &buffers.request);
            std.crypto.secureZero(u8, &buffers.reply);
            slot.outcome = answer.outcome;
            slot.state = .answered;
            // An answer to write back goes with the next tick's job, not after the
            // interval, so a stop soon after it leaves as little as can be sent twice.
            if (answer.outcome != .retry) self.next_at = @min(self.next_at, now);
            switch (answer.outcome) {
                .sent => self.counts.sent += 1,
                .retry => {
                    self.counts.retried += 1;
                    slot.state = .free;
                    std.log.info("mail: a kind {d} message will be tried again (status {d})", .{ @backingInt(slot.kind), answer.status });
                },
                .drop => {
                    self.counts.dropped += 1;
                    std.log.warn("mail: the service refused a kind {d} message (status {d}); dropping it", .{ @backingInt(slot.kind), answer.status });
                },
                .wait => {
                    self.counts.waited += 1;
                    std.log.warn("mail: not enough credits for a kind {d} message (status {d}); it waits an hour", .{ @backingInt(slot.kind), answer.status });
                },
                .key_refused => {
                    self.counts.waited += 1;
                    if (now >= self.paused_until) {
                        std.log.warn("mail: the service refused the API key (status {d}); sending pauses for an hour", .{answer.status});
                    }
                    self.paused_until = now + pause_ns;
                },
            }
            assert(slot.state == .free or slot.state == .answered);
        }

        const tls_done = @import("../live/outgoing.zig").Done;

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.running and self.phase == .writes);
            assert(self.failure == null);
            _ = self.advance(writer) catch |err| return self.fail(err);
            assert(writer.written().len > 0);
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.running and self.phase != .done);
            const step = self.query.receive(frame) catch |err| return self.fail(err);
            switch (step) {
                .pending => return .pending,
                .row => |row| {
                    var fields = row;
                    self.takeRow(&fields) catch |err| return self.fail(err);
                    return .pending;
                },
                .done => |outcome| {
                    if (outcome.sqlstate) |sqlstate| {
                        self.sqlstate = sqlstate;
                        return self.fail(error.QueryRefused);
                    }
                    return self.advance(writer) catch |err| return self.fail(err);
                },
            }
        }

        fn takeRow(self: *Self, row: *query.Row) Error!void {
            assert(self.phase != .done);
            switch (self.phase) {
                .writes => {
                    assert(row.columns == 1);
                    _ = try queue.decodeChanged(try row.field());
                },
                .expire => {
                    assert(row.columns == 1);
                    const kind = try queue.decodeExpired(try row.field());
                    self.counts.expired += 1;
                    std.log.warn("mail: dropped a kind {d} message past its give-up time or no longer wanted", .{kind});
                },
                .claim => {
                    assert(row.columns == queue.claimed_columns);
                    var fields: [queue.claimed_columns]?[]const u8 = undefined;
                    for (&fields) |*field| field.* = try row.field();
                    const id = try queue.decodeClaimedId(fields[0]);
                    const claimed = queue.decodeClaimed(fields) catch |err| {
                        // Its other fields don't read (a kind from a newer build, say): drop
                        // it by its ID rather than fail the job and the rows beside it.
                        std.log.warn("mail sweep: a claimed message doesn't read: {t}; dropping it", .{err});
                        return self.takeUnreadable(id);
                    };
                    try self.takeClaimed(claimed);
                },
                .done => unreachable,
            }
        }

        /// The next free slot for a claimed row, counted against the claim's limit.
        fn claimSlot(self: *Self) Error!u32 {
            assert(self.claimed <= self.claim_limit);
            assert(self.phase == .claim);
            if (self.claimed == self.claim_limit) return error.RowsTooMany;
            const index = for (self.slots, 0..) |slot, at| {
                if (slot.state == .free) break at;
            } else unreachable; // The limit was the free slots' count.
            self.claimed += 1;
            return @intCast(index);
        }

        /// A claimed row whose fields don't read: written back as dropped.
        fn takeUnreadable(self: *Self, id: u64) Error!void {
            assert(id > 0);
            const index = try self.claimSlot();
            self.slots[index] = .{ .state = .answered, .row_id = id, .outcome = .drop };
            self.counts.unopened += 1;
            assert(self.claimed <= self.claim_limit);
        }

        /// Copies a claimed row into the next free slot.
        fn takeClaimed(self: *Self, claimed: queue.Claimed) Error!void {
            assert(claimed.id > 0 and claimed.user_id > 0);
            const index = try self.claimSlot();
            const slot = &self.slots[index];
            slot.* = .{ .state = .claimed, .row_id = claimed.id, .kind = claimed.kind };
            const stored = claimed.stored;
            if (stored.nonce.len != seal.nonce_length or stored.tag.len != seal.tag_length) {
                // Its parts can't be copied, so it can't open: dropped as one that doesn't.
                self.counts.unopened += 1;
                slot.state = .answered;
                slot.outcome = .drop;
                return;
            }
            const row = &self.rows[index];
            row.* = .{
                .user_id = claimed.user_id,
                .key = claimed.idempotency_key,
                .version = stored.version,
                .key_id = stored.key_id,
                .nonce = stored.nonce[0..seal.nonce_length].*,
                .tag = stored.tag[0..seal.tag_length].*,
                .ciphertext = undefined,
                .len = @intCast(stored.ciphertext.len),
                .topic = claimed.topic,
            };
            @memcpy(row.ciphertext[0..stored.ciphertext.len], stored.ciphertext);
            assert(self.claimed <= self.claim_limit);
        }

        /// Starts the job's next statement, or ends the job.
        fn advance(self: *Self, writer: *wire.Writer) Error!driver.Exchange.Step {
            assert(self.phase != .done);
            assert(self.write_index <= requests_max);
            if (self.phase == .writes) {
                while (self.write_index < requests_max) {
                    const slot = &self.slots[self.write_index];
                    self.write_index += 1;
                    if (slot.state != .writing) continue;
                    try self.startWrite(slot, writer);
                    return .pending;
                }
                self.phase = .expire;
                var expire: queue.Expire.Parameters = undefined;
                for (&expire, self.held) |*parameter, id| parameter.* = .{ .int8 = @intCast(id) };
                self.query = try query.startExtended(writer, queue.Expire, &expire);
                return .pending;
            }
            if (self.phase == .expire and self.claim_limit > 0) {
                self.phase = .claim;
                var parameters: queue.Claim.Parameters = undefined;
                parameters[0] = .{ .int4 = @intCast(self.claim_limit) };
                // Sends still out count against today's cap before they are written back.
                parameters[1] = .{ .int4 = @intCast(self.day_cap -| self.sending) };
                for (parameters[2..], self.held) |*parameter, id| parameter.* = .{ .int8 = @intCast(id) };
                self.query = try query.startExtended(writer, queue.Claim, &parameters);
                return .pending;
            }
            self.phase = .done;
            return .{ .done = .idle };
        }

        fn startWrite(self: *Self, slot: *const Slot, writer: *wire.Writer) Error!void {
            assert(slot.state == .writing);
            assert(slot.row_id > 0 and slot.row_id <= std.math.maxInt(i64));
            const parameters: [1]?query.Value = .{.{ .int8 = @intCast(slot.row_id) }};
            self.query = switch (slot.outcome) {
                .sent => try query.startExtended(writer, queue.Sent, &parameters),
                .drop => try query.startExtended(writer, queue.Drop, &parameters),
                .wait, .key_refused => try query.startExtended(writer, queue.Wait, &parameters),
                .retry => unreachable, // Freed as it is answered.
            };
        }

        fn fail(self: *Self, err: Error) error{ExchangeFailed} {
            assert(self.failure == null);
            assert(self.phase != .done);
            self.failure = err;
            return error.ExchangeFailed;
        }

        /// Checks the slots: a claimed or writing slot only while a job runs, and a busy
        /// slot always names its row. Tests call it.
        pub fn checkInvariants(self: *const Self) void {
            var held: u32 = 0;
            for (self.slots) |slot| {
                held += @intFromBool(slot.state == .claimed or slot.state == .writing);
                assert(slot.state == .free or slot.row_id > 0);
            }
            assert(self.running or held == 0);
            assert(self.claimed <= self.claim_limit);
        }
    };
}
