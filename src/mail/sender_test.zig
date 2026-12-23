//! Tests of the mail sweep (sender.zig) against a model of the queue's statements and a
//! scripted mail service: each path one at a time, then seeded runs where the service goes
//! down, slows, refuses and comes back, Postgres fails jobs, and the app restarts.
//!
//! The model answers each statement the sweep starts as migration 9's SQL would, by the
//! sweep's phase: `Sent`, `Drop` and `Wait` on the row being written, `Expire`, and `Claim`
//! with its limit and the install's cap, keeping or renewing each row's idempotency key as
//! the claim does. The service delivers a message once per idempotency key it remembers
//! (fifteen minutes), as Brevo does. No test calls the real service.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const testing = std.testing;
const constants = @import("../constants.zig");
const wire = @import("../pg/wire.zig");
const driver = @import("../pg/driver.zig");
const tls = @import("../net/tls.zig");
const outgoing_type = @import("../live/outgoing.zig");
const Keys = @import("../tokens/keys.zig").Keys;
const Backend = @import("../tokens/test_backend.zig").Backend;
const message = @import("message.zig");
const queue = @import("queue.zig");
const brevo = @import("brevo.zig");
const sender_type = @import("sender.zig");

comptime {
    assert(builtin.is_test);
}

const requests_max = sender_type.requests_max;
const second: u64 = std.time.ns_per_s;
const minute: u64 = 60 * second;
const hour: u64 = 60 * minute;

/// The outgoing side, as the sweep sees it: mail requests held until the test answers.
const TestOutgoing = struct {
    held: [requests_max]?Held = @splat(null),
    done: [requests_max]outgoing_type.Done = undefined,
    done_count: u32 = 0,
    full: bool = false,
    submitted: u32 = 0,

    const Held = struct { tag: u64, request: tls.Request };

    pub fn submitMail(self: *TestOutgoing, tag: u64, request: tls.Request) outgoing_type.SubmitError!void {
        assert(request.host == .brevo);
        if (self.full) return error.PoolFull;
        const free = for (self.held, 0..) |held, index| {
            if (held == null) break index;
        } else return error.PoolFull;
        self.held[free] = .{ .tag = tag, .request = request };
        self.submitted += 1;
    }

    pub fn nextMailDone(self: *TestOutgoing) ?outgoing_type.Done {
        if (self.done_count == 0) return null;
        const first = self.done[0];
        self.done_count -= 1;
        @memmove(self.done[0..self.done_count], self.done[1 .. self.done_count + 1]);
        return first;
    }

    fn inFlight(self: *const TestOutgoing) u32 {
        var count: u32 = 0;
        for (self.held) |held| count += @intFromBool(held != null);
        return count + self.done_count;
    }

    /// Answers the request in `index` with `reply`'s bytes or a pool error.
    fn answer(self: *TestOutgoing, index: u32, outcome: tls.FetchError![]const u8) void {
        const held = self.held[index].?;
        self.held[index] = null;
        const result: tls.FetchError!u32 = if (outcome) |bytes| blk: {
            @memcpy(held.request.response[0..bytes.len], bytes);
            break :blk @intCast(bytes.len);
        } else |err| err;
        self.done[self.done_count] = .{ .tag = held.tag, .result = result };
        self.done_count += 1;
    }

    /// Forgets every request: the app stopped.
    fn drop(self: *TestOutgoing) void {
        self.held = @splat(null);
        self.done_count = 0;
    }
};

const TestStorage = struct {
    stopping: bool = false,
    full: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(self: *TestStorage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == sender_type.job_tag and now > 0);
        if (self.full) return error.QueueFull;
        assert(self.exchange == null);
        self.exchange = exchange;
    }
};

const unsubscribe = @import("unsubscribe.zig");
const Sender = sender_type.Sender(message.TestRandom, TestOutgoing);

/// A queued row in the model, as migration 9 keeps it.
const ModelRow = struct {
    id: u64,
    user_id: u64,
    kind: message.Kind,
    tries: u8 = 0,
    next_try: u64,
    give_up: u64,
    key: u64,
    key_used: ?u64 = null,
    sealed: message.Sealed,
    topic: ?unsubscribe.Topic = null,
};

const rows_model_max: u32 = 64;

/// The queue's statements over rows in memory, answering with the backend's frames.
const Model = struct {
    rows: [rows_model_max]ModelRow = undefined,
    count: u32 = 0,
    next_id: u64 = 1,
    next_key: u64 = 1,
    /// Keys each user's message used, by user ID: one message per user in the runs.
    keys_of: [rows_model_max + 1]u8 = @splat(0),
    sent_today: u32 = 0,
    sent_rows: u32 = 0,
    dropped_rows: u32 = 0,
    expired_rows: u32 = 0,
    /// Each user's choices turned off, by user ID and topic, as migration 13 keeps them.
    topics_off: [rows_model_max + 1][3]bool = @splat(@splat(false)),

    /// Whether `row` is still wanted, as the queue's `wanted` judges it.
    fn wanted(self: *const Model, row: *const ModelRow) bool {
        const topic = row.topic orelse return true;
        assert(row.user_id > 0);
        return row.user_id <= rows_model_max and !self.topics_off[row.user_id][@backingInt(topic)];
    }

    fn add(self: *Model, random: *message.TestRandom, keys: *const Keys, user_id: u64, recipient: []const u8, now: u64) !u64 {
        assert(self.count < rows_model_max);
        const mail: message.Message = .{ .recipient = recipient, .subject = "Confirm your address", .text = "https://auth.example.org/c/secret-link\n" };
        const row = &self.rows[self.count];
        row.* = .{ .id = self.next_id, .user_id = user_id, .kind = .contact_confirm, .next_try = now, .give_up = now + constants.mail_give_up_hours * hour, .key = self.next_key, .sealed = undefined };
        try message.sealMessage(message.TestRandom, random, keys, .contact_confirm, user_id, &mail, &row.sealed);
        self.count += 1;
        self.next_id += 1;
        self.next_key += 1;
        if (user_id <= rows_model_max) self.keys_of[user_id] += 1;
        return row.id;
    }

    fn find(self: *Model, id: u64) ?u32 {
        for (self.rows[0..self.count], 0..) |row, index| {
            if (row.id == id) return @intCast(index);
        }
        return null;
    }

    fn remove(self: *Model, index: u32) void {
        assert(index < self.count);
        self.rows[index] = self.rows[self.count - 1];
        self.count -= 1;
    }

    /// Answers the statement the sweep just started, as Postgres would.
    fn answer(self: *Model, sender: *Sender, now: u64, backend: *Backend) void {
        switch (sender.phase) {
            .writes => self.write(sender.slots[sender.write_index - 1], now, backend),
            .expire => self.expire(&sender.held, now, backend),
            .claim => self.claim(&sender.held, sender.claim_limit, sender.day_cap -| sender.sending, now, backend),
            .done => unreachable,
        }
    }

    fn write(self: *Model, slot: anytype, now: u64, backend: *Backend) void {
        backend.head(&.{20});
        const found = self.find(slot.row_id);
        if (found) |index| switch (slot.outcome) {
            .sent => {
                self.remove(index);
                self.sent_today += 1;
                self.sent_rows += 1;
            },
            .drop => {
                self.remove(index);
                self.dropped_rows += 1;
            },
            .wait, .key_refused => {
                self.rows[index].next_try = now + @as(u64, constants.mail_wait_seconds) * second;
                self.rows[index].tries -|= 1;
            },
            .retry => unreachable,
        };
        backend.idRow(@intFromBool(found != null));
        backend.end("SELECT 1\x00");
    }

    fn expire(self: *Model, held: []const u64, now: u64, backend: *Backend) void {
        backend.head(&.{21});
        var dropped: u32 = 0;
        var index: u32 = 0;
        while (index < self.count and dropped < queue.expire_rows_max) {
            const row = self.rows[index];
            const over = row.give_up <= now or (row.tries >= queue.tries_max and row.next_try <= now) or !self.wanted(&row);
            if (over and std.mem.findScalar(u64, held, row.id) == null) {
                kindRow(backend, @backingInt(row.kind));
                self.remove(index);
                dropped += 1;
                self.expired_rows += 1;
            } else index += 1;
        }
        backend.end("SELECT 0\x00");
    }

    fn claim(self: *Model, held: []const u64, limit: u32, day_cap: u32, now: u64, backend: *Backend) void {
        backend.head(&.{ 20, 20, 21, 25, 21, 21, 17, 17, 17, 21 });
        var room = @min(limit, day_cap -| self.sent_today);
        // Due rows in next-try order: the model holds few rows, so a pick of the earliest each time.
        while (room > 0) : (room -= 1) {
            var best: ?u32 = null;
            for (self.rows[0..self.count], 0..) |row, index| {
                const due = row.next_try <= now and row.give_up > now and row.tries < queue.tries_max and self.wanted(&row);
                if (!due or std.mem.findScalar(u64, held, row.id) != null) continue;
                if (best == null or row.next_try < self.rows[best.?].next_try) best = @intCast(index);
            }
            const index = best orelse break;
            const row = &self.rows[index];
            row.next_try = now + constants.mail_retry_minutes[@min(row.tries, queue.tries_max - 2)] * minute;
            row.tries += 1;
            const window = @as(u64, constants.mail_idempotency_seconds) * second;
            if (row.key_used) |used| {
                if (used + window <= now) {
                    row.key = self.next_key;
                    self.next_key += 1;
                    if (row.user_id <= rows_model_max) self.keys_of[row.user_id] += 1;
                    row.key_used = now;
                }
            } else row.key_used = now;
            claimedRow(backend, row);
        }
        backend.end("UPDATE 0\x00");
    }
};

fn kindRow(backend: *Backend, kind: i16) void {
    var body: [2 + 4 + 2]u8 = undefined;
    std.mem.writeInt(i16, body[0..2], 1, .big);
    std.mem.writeInt(i32, body[2..6], 2, .big);
    std.mem.writeInt(i16, body[6..8], kind, .big);
    backend.message('D', &body);
}

fn keyText(key: u64) [queue.uuid_text_length]u8 {
    var text: [queue.uuid_text_length]u8 = undefined;
    _ = std.fmt.bufPrint(&text, "00000000-0000-4000-8000-{x:0>12}", .{key}) catch unreachable;
    return text;
}

fn claimedRow(backend: *Backend, row: *const ModelRow) void {
    var body: [2 + 10 * 4 + 8 + 8 + 2 + 36 + 2 + 2 + 24 + 16 + 512 + 2]u8 = undefined;
    var id: [8]u8 = undefined;
    var user: [8]u8 = undefined;
    var kind: [2]u8 = undefined;
    std.mem.writeInt(i64, &id, @intCast(row.id), .big);
    std.mem.writeInt(i64, &user, @intCast(row.user_id), .big);
    std.mem.writeInt(i16, &kind, @backingInt(row.kind), .big);
    const key = keyText(row.key);
    const version: [2]u8 = .{ 0, 1 };
    const key_id: [2]u8 = .{ 0, row.sealed.key_id };
    var topic: [2]u8 = undefined;
    std.mem.writeInt(i16, &topic, if (row.topic) |t| @backingInt(t) else 0, .big);
    const values = [_][]const u8{ &id, &user, &kind, &key, &version, &key_id, &row.sealed.nonce, &row.sealed.tag, row.sealed.ciphertextSlice(), &topic };
    std.mem.writeInt(i16, body[0..2], values.len, .big);
    var at: u32 = 2;
    for (values) |value| {
        std.mem.writeInt(i32, body[at..][0..4], @intCast(value.len), .big);
        @memcpy(body[at + 4 ..][0..value.len], value);
        at += @intCast(4 + value.len);
    }
    backend.message('D', body[0..at]);
}

/// Everything one sweep needs, in static memory: the buffers are large.
const World = struct {
    random: message.TestRandom = .{},
    keys: Keys = undefined,
    settings: brevo.Settings = undefined,
    buffers: [requests_max]sender_type.Buffers = undefined,
    outgoing: TestOutgoing = .{},
    storage: TestStorage = .{},
    model: Model = .{},
    sender: Sender = undefined,
    wire_buffer: [8192]u8 = undefined,

    var instance: World = undefined;

    fn init(day_cap: u32) !*World {
        const world = &instance;
        world.* = .{};
        try message.testKeys(&world.keys);
        try world.settings.init("xkeysib-test-key", "auth@example.org", "Auth");
        world.restart(day_cap, 1);
        return world;
    }

    /// A new sweep over the same queue: what the app has after a restart.
    fn restart(world: *World, day_cap: u32, now: u64) void {
        world.outgoing.drop();
        world.storage = .{};
        world.sender = Sender.init(&world.keys, &world.settings, "https://auth.example.org", day_cap, &world.outgoing, &world.buffers, now);
    }

    /// Ticks once, and runs the job it submitted, if any, to its end against the model.
    fn step(world: *World, now: u64) !void {
        world.sender.tick(&world.storage, now);
        world.sender.checkInvariants();
        const exchange = world.storage.exchange orelse return;
        world.storage.exchange = null;
        var writer: wire.Writer = .init(&world.wire_buffer);
        try exchange.start(exchange.context, &writer);
        var steps: u32 = 0;
        while (steps < 2 * requests_max + 3) : (steps += 1) {
            var backend: Backend = .{};
            world.model.answer(&world.sender, now, &backend);
            writer = .init(&world.wire_buffer);
            const result = try backend.feed(exchange.context, exchange.receive, &writer);
            if (result == .done) break;
        } else return error.TestJobNeverEnded;
        world.sender.onDone(.{ .tag = sender_type.job_tag, .result = {} }, now);
        world.sender.checkInvariants();
    }

    /// The held request in `index`'s body.
    fn body(world: *const World, index: u32) []const u8 {
        const bytes = world.outgoing.held[index].?.request.bytes;
        return bytes[std.mem.find(u8, bytes, "\r\n\r\n").? + 4 ..];
    }
};

fn reply(comptime code: []const u8, comptime text: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 {s} X\r\nContent-Length: {d}\r\n\r\n{s}", .{ code, text.len, text });
}

test "sender: a queued message is sent once, its row deleted and counted, and its buffers wiped" {
    const world = try World.init(300);
    _ = try world.model.add(&world.random, &world.keys, 7, "pilot@example.org", 1);
    try world.step(1);
    try testing.expectEqual(@as(u32, 1), world.outgoing.submitted);
    const body = world.body(0);
    try testing.expect(std.mem.find(u8, body, "\"to\":[{\"email\":\"pilot@example.org\"}]") != null);
    try testing.expect(std.mem.find(u8, body, keyText(1)[0..]) != null);
    try testing.expect(std.mem.find(u8, world.outgoing.held[0].?.request.bytes, "api-key: xkeysib-test-key\r\n") != null);
    // The plaintext is gone once the request is written.
    try testing.expect(std.mem.allEqual(u8, &world.sender.plain, 0));
    world.outgoing.answer(0, reply("201", "{\"messageId\":\"<1@x>\"}"));
    try world.step(2);
    try testing.expect(std.mem.allEqual(u8, &world.buffers[0].request, 0));
    try testing.expect(std.mem.allEqual(u8, &world.buffers[0].reply, 0));
    // Written back with the next job, after the interval.
    try world.step(2 + sender_type.interval_ns);
    try testing.expectEqual(@as(u32, 0), world.model.count);
    try testing.expectEqual(@as(u32, 1), world.model.sent_today);
    try testing.expectEqual(@as(u64, 1), world.sender.counts.sent);
}

test "sender: a message with a topic carries its link, and once its choice goes off it is dropped unsent" {
    const world = try World.init(300);
    const first = try world.model.add(&world.random, &world.keys, 7, "pilot@example.org", 1);
    world.model.rows[world.model.find(first).?].topic = .alerts;
    _ = try world.model.add(&world.random, &world.keys, 8, "other@example.org", 1);
    try world.step(1);
    try testing.expectEqual(@as(u32, 2), world.outgoing.submitted);
    // The same user's message on the other topic, queued later, still goes.
    const third = try world.model.add(&world.random, &world.keys, 7, "pilot@example.org", 1);
    world.model.rows[world.model.find(third).?].topic = .leadership;
    // The link names the row's user and topic, under the current key, and checks out.
    const body = world.body(0);
    const start = std.mem.find(u8, body, "\"List-Unsubscribe\":\"<https://auth.example.org/unsubscribe?").? + "\"List-Unsubscribe\":\"<".len;
    const end = start + std.mem.findScalar(u8, body[start..], '>').?;
    const query = body[start..end][std.mem.findScalar(u8, body[start..end], '?').? + 1 ..];
    const link = unsubscribe.parse(query).?;
    try testing.expectEqual(@as(u64, 7), link.user);
    try testing.expectEqual(unsubscribe.Topic.alerts, link.topic);
    try testing.expect(unsubscribe.verify(&world.keys, &link));
    try testing.expect(std.mem.find(u8, body, "List-Unsubscribe-Post") != null);
    // The text carries the same link, in both its plain and its HTML form.
    const in_text = "\\nTo stop these emails, open this link: https://auth.example.org/unsubscribe?" ++ "u=7&t=alerts&k=";
    try testing.expect(std.mem.find(u8, body, "\"textContent\":\"https://auth.example.org/c/secret-link\\n\\n\\n-- " ++ in_text) != null);
    const in_html = "\\nTo stop these emails, open this link: https://auth.example.org/unsubscribe?u=7&amp;t=alerts&amp;k=";
    try testing.expect(std.mem.find(u8, body[std.mem.find(u8, body, "htmlContent").?..], in_html) != null);
    try testing.expect(std.mem.allEqual(u8, &world.sender.linked, 0));
    // A message with no topic carries none.
    try testing.expect(std.mem.find(u8, world.body(1), "List-Unsubscribe") == null);

    // Both get no answer; the pilot turns alerts off before the next try.
    world.outgoing.answer(0, error.Timeout);
    world.outgoing.answer(1, error.Timeout);
    try world.step(2);
    world.model.topics_off[7][@backingInt(unsubscribe.Topic.alerts)] = true;
    try world.step(2 + 2 * minute);
    // The alert is dropped unsent; the other two go.
    try testing.expectEqual(@as(u32, 4), world.outgoing.submitted);
    try testing.expectEqual(@as(u32, 2), world.model.count);
    try testing.expectEqual(@as(u32, 1), world.model.expired_rows);
    for (world.model.rows[0..world.model.count]) |row| try testing.expect(row.topic != .alerts);
}

test "sender: no answer, 429 or 5xx writes nothing, and a retry keeps the key for fifteen minutes" {
    const world = try World.init(300);
    _ = try world.model.add(&world.random, &world.keys, 7, "pilot@example.org", 1);
    const answers = [_]tls.FetchError![]const u8{ error.ConnectFailed, reply("429", ""), reply("503", ""), error.Timeout };
    const waits = [_]u64{ 1, 5, 30, 120 };
    // Tries at about 0, 1, 6 and 36 minutes: the fourth is past the first key's window.
    const keys_used = [_]u64{ 1, 1, 1, 2 };
    var now: u64 = 1;
    for (answers, waits, keys_used) |answer, wait, key| {
        try world.step(now);
        try testing.expectEqual(@as(u32, 1), world.outgoing.inFlight());
        try testing.expectEqual(key, world.model.rows[0].key);
        try testing.expect(std.mem.find(u8, world.body(0), keyText(key)[0..]) != null);
        world.outgoing.answer(0, answer);
        try world.step(now + 1);
        try testing.expectEqual(@as(u32, 1), world.model.count);
        // Not again before its retry wait.
        try world.step(now + wait * minute - second);
        try testing.expectEqual(@as(u32, 0), world.outgoing.inFlight());
        now += wait * minute + sender_type.interval_ns;
    }
    try testing.expectEqual(@as(u64, 4), world.sender.counts.retried);
    try testing.expectEqual(@as(u8, 4), world.model.rows[0].tries);
}

test "sender: a send that succeeds just before the app stops is tried again with the same key" {
    const world = try World.init(300);
    _ = try world.model.add(&world.random, &world.keys, 7, "pilot@example.org", 1);
    try world.step(1);
    const first_key = keyText(world.model.rows[0].key);
    try testing.expect(std.mem.find(u8, world.body(0), &first_key) != null);
    // The service took it; the app stops before the answer is written back.
    world.restart(300, 2);
    try world.step(2);
    try testing.expectEqual(@as(u32, 0), world.outgoing.inFlight());
    try world.step(1 + minute);
    try testing.expect(std.mem.find(u8, world.body(0), &first_key) != null);
    world.outgoing.answer(0, reply("400", "{\"code\":\"duplicate_request\",\"message\":\"Duplicate idempotency key\"}"));
    try world.step(2 + minute);
    try world.step(2 + minute + sender_type.interval_ns);
    try testing.expectEqual(@as(u32, 0), world.model.count);
    try testing.expectEqual(@as(u32, 1), world.model.sent_rows);
}

test "sender: a refused message is dropped, a lack of credits waits, a refused key pauses" {
    const world = try World.init(300);
    _ = try world.model.add(&world.random, &world.keys, 7, "a@example.org", 1);
    _ = try world.model.add(&world.random, &world.keys, 8, "b@example.org", 1);
    try world.step(1);
    try testing.expectEqual(@as(u32, 2), world.outgoing.inFlight());
    world.outgoing.answer(0, reply("400", "{\"code\":\"invalid_parameter\"}"));
    world.outgoing.answer(1, reply("400", "{\"code\":\"not_enough_credits\"}"));
    try world.step(2);
    try world.step(2 + sender_type.interval_ns);
    try testing.expectEqual(@as(u32, 1), world.model.count);
    try testing.expectEqual(@as(u32, 1), world.model.dropped_rows);
    try testing.expectEqual(@as(u8, 0), world.model.rows[0].tries);
    try testing.expect(world.model.rows[0].next_try >= hour);

    // An hour on, the key is refused: nothing is claimed for an hour after that.
    const later = 2 + sender_type.interval_ns + hour;
    try world.step(later);
    try testing.expectEqual(@as(u32, 1), world.outgoing.inFlight());
    world.outgoing.answer(0, reply("401", "{\"code\":\"unauthorized\"}"));
    try world.step(later + 1);
    try world.step(later + 1 + sender_type.interval_ns);
    try testing.expectEqual(@as(u8, 0), world.model.rows[0].tries);
    world.model.rows[0].next_try = 0;
    try world.step(later + 2 * sender_type.interval_ns + 1);
    try testing.expectEqual(@as(u32, 0), world.outgoing.inFlight());
    try world.step(later + 1 + sender_type.pause_ns);
    try testing.expectEqual(@as(u32, 1), world.outgoing.inFlight());
}

test "sender: a message past its give-up time is dropped without a try" {
    const world = try World.init(300);
    _ = try world.model.add(&world.random, &world.keys, 7, "pilot@example.org", 1);
    world.model.rows[0].next_try = 30 * hour;
    try world.step(25 * hour);
    try testing.expectEqual(@as(u32, 0), world.model.count);
    try testing.expectEqual(@as(u32, 1), world.model.expired_rows);
    try testing.expectEqual(@as(u64, 1), world.sender.counts.expired);
    try testing.expectEqual(@as(u32, 0), world.outgoing.submitted);
}

test "sender: the install's daily cap and the request slots bound what is claimed" {
    const world = try World.init(2);
    for (0..4) |index| _ = try world.model.add(&world.random, &world.keys, index + 1, "pilot@example.org", 1);
    try world.step(1);
    try testing.expectEqual(@as(u32, requests_max), world.outgoing.inFlight());
    world.outgoing.answer(0, reply("201", ""));
    world.outgoing.answer(1, reply("201", ""));
    try world.step(2);
    try world.step(2 + sender_type.interval_ns);
    try testing.expectEqual(@as(u32, 2), world.model.sent_today);
    // At the cap: nothing more today.
    try world.step(2 + 2 * sender_type.interval_ns);
    try testing.expectEqual(@as(u32, 0), world.outgoing.inFlight());
    try testing.expectEqual(@as(u32, 2), world.model.count);
}

test "sender: a full pool, a full driver or a failed job loses nothing" {
    const world = try World.init(300);
    _ = try world.model.add(&world.random, &world.keys, 7, "pilot@example.org", 1);
    world.storage.full = true;
    try world.step(1);
    try testing.expectEqual(@as(u32, 0), world.model.rows[0].tries);
    world.storage.full = false;
    world.outgoing.full = true;
    try world.step(1 + sender_type.interval_ns);
    try testing.expectEqual(@as(u64, 1), world.sender.counts.pool_full);
    try testing.expectEqual(@as(u8, 1), world.model.rows[0].tries);
    world.outgoing.full = false;
    // A job that fails keeps its answers to write.
    world.model.rows[0].next_try = 0;
    try world.step(2 + 2 * sender_type.interval_ns);
    world.outgoing.answer(0, reply("201", ""));
    const now = 3 + 3 * sender_type.interval_ns;
    world.sender.tick(&world.storage, now);
    try testing.expect(world.storage.exchange != null);
    world.storage.exchange = null;
    world.sender.onDone(.{ .tag = sender_type.job_tag, .result = error.ConnectionLost }, now);
    try testing.expectEqual(@as(u64, 1), world.sender.counts.jobs_failed);
    try world.step(now + sender_type.interval_ns);
    try testing.expectEqual(@as(u32, 0), world.model.count);
}

test "sender: no log line can carry an address, a subject or a text" {
    // Every log call in the mail module names only a kind, a status, an error or a count:
    // none takes the message, its parts, the plaintext, a request or a reply.
    const sources = [_][]const u8{
        @embedFile("sender.zig"), @embedFile("brevo.zig"), @embedFile("queue.zig"), @embedFile("message.zig"),
    };
    var logs: u32 = 0;
    for (sources) |source| {
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            const call = std.mem.find(u8, line, "std.log.") orelse continue;
            logs += 1;
            const args = line[call + (std.mem.find(u8, line[call..], "\", .{") orelse return error.TestLogLineUnread) ..];
            const words = [_][]const u8{ "opened", "mail", "recipient", "subject", "text", "plain", "request", "reply", "buffers", "row.", "settings", "key" };
            for (words) |word| try testing.expect(std.mem.find(u8, args, word) == null);
        }
    }
    try testing.expectEqual(@as(u32, 8), logs);
}

/// The scripted service: remembers each key it took for fifteen minutes and delivers once
/// per key, as Brevo does.
const Service = struct {
    seen: [256]struct { key: [queue.uuid_text_length]u8, at: u64 } = undefined,
    seen_count: u32 = 0,
    delivered: u32 = 0,
    /// Deliveries by the recipient's number (pilot<n>@example.org).
    delivered_to: [rows_model_max + 1]u8 = @splat(0),

    fn take(self: *Service, body: []const u8, now: u64) bool {
        const marker = "\"idempotencyKey\":\"";
        const at = std.mem.find(u8, body, marker).? + marker.len;
        const key = body[at..][0..queue.uuid_text_length];
        const window = @as(u64, constants.mail_idempotency_seconds) * second;
        for (self.seen[0..self.seen_count]) |entry| {
            if (std.mem.eql(u8, &entry.key, key) and entry.at + window > now) return false;
        }
        assert(self.seen_count < self.seen.len);
        self.seen[self.seen_count] = .{ .key = key.*, .at = now };
        self.seen_count += 1;
        self.delivered += 1;
        self.delivered_to[recipientNumber(body)] += 1;
        return true;
    }
};

/// The n of the body's recipient, pilot<n>@example.org.
fn recipientNumber(body: []const u8) u32 {
    const marker = "\"to\":[{\"email\":\"pilot";
    const at = std.mem.find(u8, body, marker).? + marker.len;
    const end = std.mem.findScalar(u8, body[at..], '@').?;
    const number = std.fmt.parseInt(u32, body[at..][0..end], 10) catch unreachable;
    assert(number <= rows_model_max);
    return number;
}

/// One seeded run: messages queued over an hour, the service down, slow and refusing at
/// random, jobs failing and the app restarting; then a healthy day to drain.
fn simulate(seed: u64) !void {
    const world = try World.init(300);
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var service: Service = .{};
    var queued: u32 = 0;
    var now: u64 = 1;
    const tick: u64 = 10 * second;
    const ticks_rough: u32 = 360;
    const ticks_total: u32 = ticks_rough + 9000;
    for (0..ticks_total) |index| {
        const rough = index < ticks_rough;
        if (rough and queued < 40 and random.uintLessThan(u8, 100) < 12) {
            var recipient: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&recipient, "pilot{d}@example.org", .{queued + 1});
            _ = try world.model.add(&world.random, &world.keys, queued + 1, text, now);
            queued += 1;
        }
        if (rough and random.uintLessThan(u16, 1000) < 4) world.restart(300, now);
        // Answer what is held, at random under rough weather, at once otherwise.
        for (0..requests_max) |slot_index| {
            const slot: u32 = @intCast(slot_index);
            if (world.outgoing.held[slot] == null) continue;
            if (rough and random.boolean()) continue;
            const weather: u8 = if (rough) random.uintLessThan(u8, 100) else 99;
            // Down, busy or refusing: nothing delivered. Slow: delivered, the answer lost.
            const answer: tls.FetchError![]const u8 = if (weather < 10)
                error.ConnectFailed
            else if (weather < 15)
                reply("503", "")
            else if (weather < 20)
                reply("429", "")
            else if (weather < 22)
                reply("401", "")
            else if (weather < 32) blk: {
                _ = service.take(world.body(slot), now);
                break :blk error.Timeout;
            } else if (service.take(world.body(slot), now))
                reply("201", "{\"messageId\":\"<x@y>\"}")
            else
                reply("400", "{\"code\":\"duplicate_request\"}");
            world.outgoing.answer(slot, answer);
        }
        if (rough and random.uintLessThan(u8, 100) < 5) {
            world.sender.tick(&world.storage, now);
            if (world.storage.exchange != null) {
                world.storage.exchange = null;
                world.sender.onDone(.{ .tag = sender_type.job_tag, .result = error.TimedOut }, now);
            }
        } else try world.step(now);
        try testing.expect(world.outgoing.inFlight() <= requests_max);
        // Never the same message out twice at once.
        if (world.outgoing.held[0] != null and world.outgoing.held[1] != null) {
            try testing.expect(recipientNumber(world.body(0)) != recipientNumber(world.body(1)));
        }
        now += tick;
    }
    // A healthy day later every message is sent, dropped or given up, never lost.
    try testing.expectEqual(@as(u32, 0), world.model.count);
    try testing.expectEqual(queued, world.model.sent_rows + world.model.dropped_rows + world.model.expired_rows);
    // Each message was delivered at most once per key it used, and none was lost unsent
    // but by a refusal or giving up.
    try testing.expect(service.delivered >= world.model.sent_rows);
    for (1..queued + 1) |user| {
        try testing.expect(service.delivered_to[user] <= world.model.keys_of[user]);
    }
}

test "sender: seeded runs through a mail service that goes down, slows and refuses" {
    for (1..9) |seed| try simulate(seed);
}
