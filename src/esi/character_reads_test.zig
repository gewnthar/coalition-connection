//! Tests for character_reads.zig: each step of a job against a scripted store, refresher
//! and ESI queue.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const tls = @import("../net/tls.zig");
const seal = @import("../tokens/seal.zig");
const refresh = @import("../tokens/refresh.zig");
const scopes = @import("../sso/scopes.zig");
const queue = @import("queue.zig");
const answer = @import("answer.zig");
const parts = @import("character_parts.zig");
const limits = @import("limits.zig");
const store = @import("character_store.zig");
const reads = @import("character_reads.zig");

const FakeStore = struct {
    busy: bool = false,
    jobs: [reads.running_max]?reads.Job = @splat(null),
    submitted: u32 = 0,

    pub fn submit(self: *FakeStore, slot: u8, job: reads.Job, now: u64) error{Busy}!void {
        assert(now > 0);
        if (self.busy) return error.Busy;
        assert(self.jobs[slot] == null);
        self.jobs[slot] = job;
        self.submitted += 1;
    }

    fn take(self: *FakeStore, slot: u8) reads.Job {
        const job = self.jobs[slot].?;
        self.jobs[slot] = null;
        return job;
    }
};

const FakeRefresh = struct {
    busy: bool = false,
    started: u32 = 0,
    outcome: refresh.Outcome = .refreshed,
    access: []const u8 = "access.token",
    tag: ?u64 = null,
    character_id: u64 = 0,
    sealed: seal.Sealed = std.mem.zeroes(seal.Sealed),
    released: u32 = 0,

    pub fn start(self: *FakeRefresh, tag: u64, character_id: u64, stored: seal.Stored, stored_at_us: i64) refresh.StartError!u32 {
        assert(stored_at_us != 0);
        if (self.busy) return error.Busy;
        if (stored.ciphertext.len == 0) return error.CiphertextLengthWrong;
        assert(self.tag == null);
        self.tag = tag;
        self.character_id = character_id;
        self.started += 1;
        return 0;
    }

    pub fn finish(self: *FakeRefresh, tag: u64, fetched: tls.FetchError!u32, now_unix: i64) ?u32 {
        _ = fetched catch {};
        assert(now_unix > 0);
        if (self.tag != tag) return null;
        return 0;
    }

    pub fn result(self: *FakeRefresh, index: u32) refresh.Result {
        assert(index == 0);
        self.sealed.len = 1;
        return .{
            .character_id = self.character_id,
            .outcome = self.outcome,
            .stored_at_us = 1,
            .sealed = if (self.outcome == .refreshed) &self.sealed else null,
            .access = if (self.outcome == .refreshed) self.access else "",
        };
    }

    pub fn release(self: *FakeRefresh, index: u32) void {
        assert(index == 0 and self.tag != null);
        self.tag = null;
        self.released += 1;
    }
};

const FakeEsi = struct {
    full: bool = false,
    last: ?queue.Request = null,
    token: [64]u8 = undefined,
    token_len: u32 = 0,
    generation: queue.Generation = 0,
    released: u32 = 0,

    pub fn enqueue(self: *FakeEsi, request: queue.Request, now: u64) queue.EnqueueError!queue.Ticket {
        assert(now > 0);
        if (self.full) return error.QueueFull;
        const token = request.params.token.?;
        @memcpy(self.token[0..token.len], token);
        self.token_len = @intCast(token.len);
        self.last = request;
        self.generation += 1;
        return .{ .index = 0, .generation = self.generation };
    }

    pub fn release(self: *FakeEsi, ticket: queue.Ticket) void {
        assert(ticket.generation == self.generation);
        self.released += 1;
    }

    fn reply(self: *FakeEsi, status: u16, body: []const u8, etag: ?[]const u8) queue.Answer {
        const request = self.last.?;
        return .{ .tag = request.tag, .ticket = .{ .index = 0, .generation = self.generation }, .result = answer.Response{
            .status = status,
            .body = body,
            .headers = .{ .etag = etag, .expires = "Thu, 24 Dec 2026 12:00:00 GMT" },
        } };
    }
};

const Reads = reads.Reads(FakeStore, FakeRefresh, FakeEsi);

const wall: i64 = 1_798_000_000;
const user: u64 = 7;
const character: u32 = 90000001;

const Run = struct {
    store: FakeStore = .{},
    refresher: FakeRefresh = .{},
    esi: FakeEsi = .{},
    reads: Reads = undefined,

    fn init(run: *Run) void {
        run.reads.init(&run.store, &run.refresher, &run.esi);
    }

    /// Answers slot 0's plan with a token, the scopes held, the tick and stored rows.
    fn plan(run: *Run, held: scopes.Mask, ticked: bool, rows: []const parts.Stored) void {
        const job = run.store.take(0);
        const out = job.plan.out;
        out.* = .{ .version = 1, .ciphertext_len = 1, .stored_at_us = 5, .scopes = held, .ticked = if (ticked) 0b110 else 0 };
        out.ciphertext[0] = 9;
        for (rows, 0..) |row, index| out.parts[index].stored = row;
        run.done(1);
    }

    /// Answers slot 0's plan with a token holding `held` and the features `ticked`, nothing
    /// stored.
    fn planTicked(run: *Run, held: scopes.Mask, ticked: u64) void {
        const out = run.store.take(0).plan.out;
        out.* = .{ .version = 1, .ciphertext_len = 1, .stored_at_us = 5, .scopes = held, .ticked = ticked };
        out.ciphertext[0] = 9;
        run.done(1);
    }

    /// Ends slot 0's store job with `rows`.
    fn done(run: *Run, rows: u32) void {
        run.store.jobs[0] = null;
        run.reads.onStored(0, rows, 1, wall);
    }

    fn check(run: *Run) void {
        run.reads.checkInvariants();
    }
};

test "character reads: nothing due ends after the plan, with no refresh" {
    var run: Run = .{};
    run.init();
    try testing.expectEqual(reads.Requested.queued, try run.reads.request(character, user));
    try testing.expectEqual(reads.Requested.already, try run.reads.request(character, user));
    try testing.expect(run.reads.busy(user));
    run.reads.tick(1, wall);
    const fresh: parts.Stored = .{ .read_at = wall - 10, .expires_at = wall + 50 };
    run.plan(scopes.known, true, &.{ fresh, fresh, fresh, fresh, fresh, fresh });
    try testing.expectEqual(@as(u32, 0), run.refresher.started);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.nothing_due)]);
    try testing.expect(!run.reads.busy(user));
    run.check();
}

test "character reads: unticked or ungranted parts are never asked for" {
    var run: Run = .{};
    run.init();
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    run.plan(scopes.known, false, &.{});
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.nothing_due)]);
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    // Only the wallet's scope: only the wallet is asked for.
    run.plan(parts.Part.wallet.scope(), true, &.{});
    try testing.expectEqual(@as(u32, 1), run.refresher.started);
    try testing.expect(run.reads.onFetched(reads.refreshTag(0), 100, 1, wall));
    const token = run.store.take(0);
    try testing.expectEqual(@as(u64, character), token.refreshed.character_id);
    try testing.expectEqual(@as(i64, 5), token.refreshed.stored_at_us);
    run.done(1);
    try testing.expectEqual(parts.Part.wallet.routeOf(), run.esi.last.?.params.route);
    try testing.expectEqualStrings("access.token", run.esi.token[0..run.esi.token_len]);
    run.reads.onAnswer(run.esi.reply(200, "1.5", "\"w1\""), 1, wall);
    const wallet = run.store.take(0);
    try testing.expectEqual(@as(i64, 150), wallet.wallet.cents);
    try testing.expectEqualStrings("\"w1\"", wallet.wallet.meta.etag.?);
    run.done(1);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.done)]);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.asked[@backingInt(parts.Part.wallet)]);
    try testing.expectEqual(@as(u64, 0), run.reads.counts.asked[@backingInt(parts.Part.skills)]);
    run.check();
}

test "character reads: a full job asks each part, keeping on after failures" {
    var run: Run = .{};
    run.init();
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    const etagged: parts.Stored = .{ .read_at = wall - 600, .expires_at = wall - 1 };
    run.plan(scopes.known, true, &.{ .{}, .{}, etagged, .{}, .{} });
    _ = run.reads.onFetched(reads.refreshTag(0), 100, 1, wall);
    run.done(1);
    // Skills: answered and stored.
    run.reads.onAnswer(run.esi.reply(200, "{\"skills\":[],\"total_sp\":5}", null), 1, wall);
    try testing.expectEqual(@as(i64, 5), run.store.take(0).skills.summary.total_sp);
    run.done(1);
    // Queue: an unreadable answer keeps what was stored.
    try testing.expectEqual(parts.Part.skillqueue.routeOf(), run.esi.last.?.params.route);
    run.reads.onAnswer(run.esi.reply(200, "{", null), 1, wall);
    try testing.expectEqual(@as(?reads.Job, null), run.store.jobs[0]);
    // Location: a 304 moves only the times.
    try testing.expectEqual(wall - 1, run.esi.last.?.stored.expires);
    run.reads.onAnswer(run.esi.reply(304, "", null), 1, wall);
    try testing.expectEqual(parts.Part.location, run.store.take(0).unchanged.part);
    run.done(1);
    // Ship: a 403 marks it refused.
    run.reads.onAnswer(run.esi.reply(403, "", null), 1, wall);
    try testing.expectEqual(parts.Part.ship, run.store.take(0).refused.part);
    run.done(1);
    // On the last of My characters' parts the job still counts as the page's.
    try testing.expect(run.reads.busy(user));
    // Wallet: no answer at all keeps what was stored.
    run.reads.onAnswer(.{ .tag = reads.esiTag(0), .ticket = .{ .index = 0, .generation = run.esi.generation }, .result = error.DeadlinePassed }, 1, wall);
    try testing.expectEqual(@as(u64, 0), run.reads.counts.ended[@backingInt(reads.Outcome.done)]);
    // Attributes, read with the same tick: answered and stored, and the job ends.
    try testing.expectEqual(parts.Part.attributes.routeOf(), run.esi.last.?.params.route);
    run.reads.onAnswer(run.esi.reply(200, "{\"charisma\":17,\"intelligence\":27,\"memory\":21,\"perception\":20,\"willpower\":19}", null), 1, wall);
    try testing.expectEqual(@as(u8, 27), run.store.take(0).attributes.read.intelligence);
    run.done(1);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.done)]);
    try testing.expectEqual(@as(u32, 5), run.esi.released);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.failed[@backingInt(parts.Part.skillqueue)]);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.failed[@backingInt(parts.Part.wallet)]);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.unchanged[@backingInt(parts.Part.location)]);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.refused[@backingInt(parts.Part.ship)]);
    try testing.expect(std.mem.allEqual(u8, &run.reads.slots[0].access, 0));
    run.check();
}

test "character reads: a refused refresh forgets the token, a failed one changes nothing" {
    var run: Run = .{};
    run.init();
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    run.plan(scopes.known, true, &.{});
    run.refresher.outcome = .refused;
    _ = run.reads.onFetched(reads.refreshTag(0), 100, 1, wall);
    const forget = run.store.take(0);
    try testing.expectEqual(@as(i64, 5), forget.forget.stored_at_us);
    run.done(1);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.grant_refused)]);

    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    run.plan(scopes.known, true, &.{});
    run.refresher.outcome = .failed;
    _ = run.reads.onFetched(reads.refreshTag(0), error.ConnectFailed, 1, wall);
    try testing.expectEqual(@as(?reads.Job, null), run.store.jobs[0]);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.refresh_failed)]);
    try testing.expectEqual(@as(u32, 2), run.refresher.released);
    // Another component's pool result isn't taken.
    try testing.expect(!run.reads.onFetched(0x1234, 100, 1, wall));
    run.check();
}

test "character reads: a character gone mid-job ends it, and a token stored meanwhile wins" {
    var run: Run = .{};
    run.init();
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    // No row: not this person's character, or no token.
    run.done(0);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.gone)]);

    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    run.plan(scopes.known, true, &.{});
    _ = run.reads.onFetched(reads.refreshTag(0), 100, 1, wall);
    run.done(0);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.token_changed)]);
    try testing.expectEqual(@as(?queue.Request, null), run.esi.last);

    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    run.plan(scopes.known, true, &.{});
    _ = run.reads.onFetched(reads.refreshTag(0), 100, 1, wall);
    run.done(1);
    run.reads.onAnswer(run.esi.reply(200, "{\"skills\":[],\"total_sp\":5}", null), 1, wall);
    _ = run.store.take(0);
    // The guard found no token or tick: nothing more is asked for.
    run.done(0);
    try testing.expectEqual(@as(u64, 2), run.reads.counts.ended[@backingInt(reads.Outcome.gone)]);
    try testing.expectEqual(parts.Part.skills.routeOf(), run.esi.last.?.params.route);
    run.check();
}

test "character reads: busy parts wait for the next tick, and an unchecked access token reads nothing" {
    var run: Run = .{};
    run.init();
    run.store.busy = true;
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    try testing.expectEqual(@as(u32, 0), run.store.submitted);
    run.store.busy = false;
    run.reads.tick(2, wall);
    run.refresher.busy = true;
    run.plan(scopes.known, true, &.{});
    try testing.expectEqual(@as(u32, 0), run.refresher.started);
    run.refresher.busy = false;
    run.reads.tick(3, wall);
    try testing.expectEqual(@as(u32, 1), run.refresher.started);
    run.refresher.access = "";
    _ = run.reads.onFetched(reads.refreshTag(0), 100, 1, wall);
    // The new refresh token is still stored.
    _ = run.store.take(0).refreshed;
    run.done(1);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.access_unverifiable)]);
    try testing.expectEqual(@as(?queue.Request, null), run.esi.last);
    run.check();
}

test "character reads: the waiting line holds 256 and refuses the next at once" {
    const static = struct {
        var run: Run = .{};
    };
    static.run.init();
    for (0..reads.waiting_max) |index| {
        try testing.expectEqual(reads.Requested.queued, try static.run.reads.request(@intCast(index + 1), user));
    }
    try testing.expectError(error.QueueFull, static.run.reads.request(reads.waiting_max + 1, user));
    try testing.expectError(error.CharacterIdInvalid, static.run.reads.request(0, user));
    static.run.reads.tick(1, wall);
    try testing.expectEqual(reads.running_max, static.run.reads.running());
    try testing.expectEqual(@as(u32, reads.running_max), static.run.store.submitted);
    try testing.expectEqual(reads.Requested.queued, try static.run.reads.request(reads.waiting_max + 1, user));
    static.run.check();
}

test "character reads: a sweep's job reads only last time in game, in the background lane" {
    var run: Run = .{};
    run.init();
    try testing.expectEqual(@as(u32, reads.sweep_max), run.reads.sweepRoom(.online));
    try run.reads.requestSweep(.online, character, user, 1, wall);
    try testing.expectEqual(@as(u32, 1), run.reads.sweeping());
    // One job a character: a pilot's never runs beside it.
    try testing.expectEqual(reads.Requested.already, try run.reads.request(character, user));
    // Every part due, both features ticked: only last time in game is wanted.
    run.plan(scopes.known, true, &.{});
    try testing.expect(run.reads.onFetched(reads.refreshTag(0), 100, 1, wall));
    _ = run.store.take(0);
    run.done(1);
    try testing.expectEqual(parts.Part.online.routeOf(), run.esi.last.?.params.route);
    try testing.expectEqual(limits.Lane.background, run.esi.last.?.lane);
    run.reads.onAnswer(run.esi.reply(200, "{\"online\":false,\"last_logout\":\"2026-12-20T12:30:00Z\"}", null), 1, wall);
    const stored = run.store.take(0);
    try testing.expectEqual(@as(?i64, 1_797_769_800), stored.online.seen);
    run.done(1);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.done)]);
    try testing.expectEqual(@as(u64, 0), run.reads.counts.asked[@backingInt(parts.Part.skills)]);
    try testing.expectEqual(@as(u32, 0), run.reads.sweeping());
    run.check();
}

test "character reads: a sweep's job needs the feature ticked, and a pilot's never reads it" {
    var run: Run = .{};
    run.init();
    try run.reads.requestSweep(.online, character, user, 1, wall);
    // Only My characters ticked: nothing is due for the sweep.
    const job = run.store.take(0);
    job.plan.out.* = .{ .version = 1, .ciphertext_len = 1, .stored_at_us = 5, .scopes = scopes.known, .ticked = 0b10 };
    run.done(1);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.nothing_due)]);
    // A pilot's job with only last time in game ticked has nothing due either.
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    const mine = run.store.take(0);
    mine.plan.out.* = .{ .version = 1, .ciphertext_len = 1, .stored_at_us = 5, .scopes = scopes.known, .ticked = 0b100 };
    run.done(1);
    try testing.expectEqual(@as(u64, 2), run.reads.counts.ended[@backingInt(reads.Outcome.nothing_due)]);
    try testing.expectEqual(@as(u32, 0), run.refresher.started);
    run.check();
}

test "character reads: sweep jobs take at most their share, and never ahead of a waiting pilot" {
    var run: Run = .{};
    run.init();
    var id: u32 = 1;
    while (id <= reads.sweep_max) : (id += 1) try run.reads.requestSweep(.online, id, user, 1, wall);
    try testing.expectEqual(@as(u32, 0), run.reads.sweepRoom(.online));
    try testing.expectError(error.Busy, run.reads.requestSweep(.online, id, user, 1, wall));
    try testing.expectEqual(@as(u64, 1), run.reads.counts.sweep_refused);
    var pilot: u32 = 100;
    while (pilot < 100 + reads.running_max - reads.sweep_max) : (pilot += 1) _ = try run.reads.request(pilot, user);
    run.reads.tick(1, wall);
    // Every slot taken: the pilots' jobs filled the rest.
    try testing.expectEqual(@as(u32, reads.running_max), run.reads.running());
    run.check();
    // A pilot's job that waits keeps the sweep out of a free slot: its job goes after.
    var other: Run = .{};
    other.init();
    _ = try other.reads.request(character, user);
    try testing.expectEqual(@as(u32, 0), other.reads.sweepRoom(.online));
    try other.reads.requestSweep(.online, character + 1, user, 1, wall);
    try testing.expectEqual(@as(u32, 0), other.reads.running());
    other.reads.tick(1, wall);
    try testing.expectEqual(character, other.reads.slots[0].character_id);
    try testing.expect(!other.reads.slots[0].sweep and other.reads.slots[1].sweep);
    try testing.expectEqual(@as(u32, reads.sweep_max - 1), other.reads.sweepRoom(.online));
    other.check();
}

test "character reads: a second sweep's job for a character waits for the first, never lost" {
    var run: Run = .{};
    run.init();
    try run.reads.requestSweep(.planets, character, user, 1, wall);
    try run.reads.requestSweep(.contracts, character, user, 1, wall);
    try run.reads.requestSweep(.corp_contracts, character, user, 1, wall);
    // One runs and two wait, each holding a sweep job's place.
    try testing.expectEqual(@as(u32, 1), run.reads.running());
    try testing.expectEqual(@as(u32, reads.sweep_max - 3), run.reads.sweepRoom(.online));
    // Another character's starts at once; past `sweep_max` a job is refused.
    try run.reads.requestSweep(.online, character + 1, user, 1, wall);
    try testing.expectEqual(@as(u32, 2), run.reads.running());
    try testing.expectError(error.Busy, run.reads.requestSweep(.online, character + 2, user, 1, wall));
    run.check();
    // Nothing ticked, so each job ends after its plan, and the next one waiting starts.
    for ([_]parts.Part{ .planets, .contracts, .corp_contracts }) |part| {
        run.reads.tick(1, wall);
        try testing.expectEqual(part, run.reads.slots[0].sweep_part);
        try testing.expectEqual(character, run.reads.slots[0].character_id);
        const job = run.store.take(0);
        job.plan.out.* = .{ .version = 1, .ciphertext_len = 1, .stored_at_us = 5, .scopes = scopes.known, .ticked = 0 };
        run.done(1);
        run.check();
    }
    run.reads.tick(1, wall);
    try testing.expectEqual(@as(u32, 1), run.reads.sweeping());
    try testing.expectEqual(@as(u64, 4), run.reads.counts.sweep_started);
    // A sweep's job that waits keeps no pilot's out: the pilot's goes first, in its place.
    _ = try run.reads.request(character + 5, user);
    try run.reads.requestSweep(.skillqueue, character + 5, user, 1, wall);
    run.reads.tick(1, wall);
    try testing.expect(!run.reads.slots[0].sweep and run.reads.slots[0].character_id == character + 5);
    try testing.expectEqual(@as(u32, 2), run.reads.sweeping());
    run.check();
}

test "character reads: the sweeps never claim the same slots, and take turns while both want room" {
    var run: Run = .{};
    run.init();
    const max: u32 = reads.sweep_max;
    // Online alone gets every slot; its claim holds them until it ends.
    try testing.expectEqual(max, run.reads.sweepRoom(.online));
    run.reads.sweepClaiming(.online, max);
    try testing.expectEqual(@as(u32, 0), run.reads.sweepRoom(.skillqueue));
    run.reads.sweepClaimed(.online, max);
    // The turn passed: with both wanting room, only the skill queues get any.
    try testing.expectEqual(max, run.reads.sweepRoom(.skillqueue));
    try testing.expectEqual(@as(u32, 0), run.reads.sweepRoom(.online));
    run.reads.sweepClaiming(.skillqueue, 1);
    try testing.expectEqual(max - 1, run.reads.sweepRoom(.online));
    run.reads.sweepClaiming(.online, max - 1);
    run.reads.sweepClaimed(.skillqueue, 1);
    run.reads.sweepClaimed(.online, max - 1);
    // A claim of none (judging only) leaves the sweep wanting: the other waits its turn.
    try testing.expectEqual(max, run.reads.sweepRoom(.skillqueue));
    run.reads.sweepClaiming(.skillqueue, 0);
    run.reads.sweepClaimed(.skillqueue, 0);
    try testing.expectEqual(@as(u32, 0), run.reads.sweepRoom(.online));
    try testing.expectEqual(max, run.reads.sweepRoom(.skillqueue));
    run.reads.sweepClaiming(.skillqueue, 2);
    run.reads.sweepClaimed(.skillqueue, 2);
    try testing.expectEqual(max, run.reads.sweepRoom(.online));
    // A sweep's job reads only its own part.
    try run.reads.requestSweep(.skillqueue, character, user, 1, wall);
    try testing.expect(run.reads.slots[0].sweep and run.reads.slots[0].sweep_part == .skillqueue);
    run.check();
}

fn inventoryReply(esi: *FakeEsi, status: u16, body: []const u8, pages: ?[]const u8) queue.Answer {
    return .{ .tag = esi.last.?.tag, .ticket = .{ .index = 0, .generation = esi.generation }, .result = answer.Response{
        .status = status,
        .body = body,
        .headers = .{ .expires = "Thu, 24 Dec 2026 12:00:00 GMT", .pages = pages, .last_modified = "Thu, 24 Dec 2026 10:00:00 GMT" },
    } };
}

test "character reads: an inventory read walks its pages under one read number, and ends the job" {
    var run: Run = .{};
    run.init();
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    // Only Inventory ticked and granted: no other part is asked for.
    try testing.expect(run.reads.busy(user));
    run.planTicked(parts.Part.inventory.scope(), 0b1000);
    // Only the inventory is due: My characters has nothing of its own waiting.
    try testing.expect(!run.reads.busy(user));
    try testing.expect(run.reads.holds(character));
    _ = run.reads.onFetched(reads.refreshTag(0), 100, 1, wall);
    // The store is busy for the first step: it goes again on the next tick.
    run.store.jobs[0] = null;
    run.store.busy = true;
    run.reads.onStored(0, 1, 1, wall);
    try testing.expectEqual(@as(?reads.Job, null), run.store.jobs[0]);
    run.store.busy = false;
    run.reads.tick(1, wall);
    const begin = run.store.take(0).inventory.begin;
    try testing.expectEqual(character, begin.character_id);
    begin.out.* = 4;
    run.done(1);
    const asked = run.esi.last.?;
    try testing.expectEqual(@import("route.zig").Route.assets, asked.params.route);
    try testing.expectEqual(@as(u16, 1), asked.params.page);
    try testing.expectEqual(queue.Lane.live, asked.lane);
    // No ETag goes: a read is stored whole or not at all.
    try testing.expectEqual(@as(?[]const u8, null), asked.params.etag);
    run.reads.onAnswer(inventoryReply(&run.esi, 200, "[]", "1"), 1, wall);
    try testing.expectEqual(@as(i64, 4), run.store.take(0).inventory.items.read);
    // The queue is full for the blueprints: asked again on the next tick.
    run.esi.full = true;
    run.done(1);
    run.reads.tick(1, wall);
    try testing.expectEqual(@import("route.zig").Route.assets, run.esi.last.?.params.route);
    run.esi.full = false;
    run.reads.tick(1, wall);
    try testing.expectEqual(@import("route.zig").Route.blueprints, run.esi.last.?.params.route);
    run.reads.onAnswer(inventoryReply(&run.esi, 200, "[]", "1"), 1, wall);
    _ = run.store.take(0).inventory.blueprints;
    run.done(1);
    _ = run.store.take(0).inventory.wanted;
    run.done(0);
    try testing.expectEqual(@as(i64, 4), run.store.take(0).inventory.switch_read.read);
    run.check();
    run.done(1);
    // Then one structure to name, asked with the character's token in the background lane.
    const wanted = run.store.take(0).inventory.structures;
    try testing.expectEqual(@as(i64, 4), wanted.read);
    wanted.out[0] = 1035466617946;
    run.done(1);
    const structure = run.esi.last.?;
    try testing.expectEqual(@import("route.zig").Route.structure, structure.params.route);
    try testing.expectEqual(@as(u64, 1035466617946), structure.params.structure);
    try testing.expectEqual(character, structure.params.subject);
    try testing.expectEqual(queue.Lane.background, structure.lane);
    run.reads.onAnswer(inventoryReply(&run.esi, 403, "{}", null), 1, wall);
    const kept = run.store.take(0).inventory.structure;
    try testing.expectEqualStrings("", kept.name);
    try testing.expectEqual(@as(u64, 1035466617946), kept.structure_id);
    run.done(1);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.stored[@backingInt(parts.Part.inventory)]);
    try testing.expectEqual(@as(u64, 3), run.reads.counts.asked[@backingInt(parts.Part.inventory)]);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.done)]);
    try testing.expectEqual(@as(u32, 3), run.esi.released);
    try testing.expect(std.mem.allEqual(u8, &run.reads.slots[0].access, 0));
    run.check();
}

test "character reads: an inventory store that finds nothing ends the job as gone, one token scope short reads nothing" {
    var run: Run = .{};
    run.init();
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    run.planTicked(scopes.bitOf("esi-assets.read_assets.v1").?, 0b1000);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.nothing_due)]);
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    run.planTicked(parts.Part.inventory.scope(), 0b1000);
    _ = run.reads.onFetched(reads.refreshTag(0), 100, 1, wall);
    run.done(1);
    _ = run.store.take(0).inventory.begin;
    run.done(0);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.gone)]);
    run.check();
}

test "character reads: a commander's Record reads the fleet and its members in the live lane, then stores once" {
    var run: Run = .{};
    run.init();
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    // The plan keeps the fleet's bit only while an ask waits: here it does.
    run.planTicked(parts.Part.fleet.scope(), @as(u64, 1) << parts.Part.fleet.feature());
    _ = run.reads.onFetched(reads.refreshTag(0), 100, 1, wall);
    run.done(1);
    try testing.expectEqual(parts.Part.fleet.routeOf(), run.esi.last.?.params.route);
    try testing.expectEqual(limits.Lane.live, run.esi.last.?.lane);
    run.reads.onAnswer(run.esi.reply(200, "{\"fleet_id\":1234567890123,\"fleet_boss_id\":90000001}", null), 1, wall);
    const members = run.esi.last.?;
    try testing.expectEqual(@import("route.zig").Route.fleet_members, members.params.route);
    try testing.expectEqual(@as(u64, 1234567890123), members.params.structure);
    try testing.expectEqual(limits.Lane.live, members.lane);
    run.reads.onAnswer(run.esi.reply(200, "[{\"character_id\":90000001},{\"character_id\":90000002}]", null), 1, wall);
    const stored = run.store.take(0).fleet;
    try testing.expectEqual(@import("fleet_walk.zig").Outcome.recorded, stored.outcome);
    try testing.expectEqual(@as(u64, 1234567890123), stored.fleet_id);
    try testing.expectEqualSlices(u32, &.{ 90000001, 90000002 }, stored.members);
    // The store is stamped with the wall clock: the walk keeps none.
    try testing.expectEqual(wall, stored.wall);
    run.done(1);
    run.reads.tick(1, wall);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.done)]);
    try testing.expectEqual(@as(u64, 2), run.reads.counts.asked[@backingInt(parts.Part.fleet)]);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.stored[@backingInt(parts.Part.fleet)]);
    try testing.expectEqual(@as(u32, 2), run.esi.released);
    try testing.expect(std.mem.allEqual(u8, &run.reads.slots[0].access, 0));
    run.check();
}

test "character reads: the fleet is never read without a waiting ask, and a failed store is counted" {
    var run: Run = .{};
    run.init();
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    // The scope alone, with no ask's bit: nothing is due.
    run.planTicked(parts.Part.fleet.scope(), 0);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.nothing_due)]);
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    run.planTicked(parts.Part.fleet.scope(), @as(u64, 1) << parts.Part.fleet.feature());
    _ = run.reads.onFetched(reads.refreshTag(0), 100, 1, wall);
    run.done(1);
    // Not the boss: stored with no members and no second ask.
    run.reads.onAnswer(run.esi.reply(200, "{\"fleet_id\":55,\"fleet_boss_id\":42}", null), 1, wall);
    const stored = run.store.take(0).fleet;
    try testing.expectEqual(@import("fleet_walk.zig").Outcome.not_boss, stored.outcome);
    try testing.expectEqual(@as(usize, 0), stored.members.len);
    run.store.jobs[0] = null;
    run.reads.onStored(0, error.StoreFailed, 1, wall);
    run.reads.tick(1, wall);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.failed[@backingInt(parts.Part.fleet)]);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.asked[@backingInt(parts.Part.fleet)]);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.done)]);
    run.check();
}

test "character reads: an ask while the character's job runs queues it again when that one ends" {
    var run: Run = .{};
    run.init();
    _ = try run.reads.request(character, user);
    run.reads.tick(1, wall);
    // The Record comes after the plan was asked for: the running job can't read it.
    try testing.expectEqual(reads.Requested.already, try run.reads.request(character, user));
    try testing.expect(run.reads.slots[0].again);
    run.planTicked(parts.Part.fleet.scope(), 0);
    try testing.expectEqual(@as(u64, 1), run.reads.counts.ended[@backingInt(reads.Outcome.nothing_due)]);
    // Ended, it left a job of its own waiting for the character, planned anew.
    try testing.expect(!run.reads.slots[0].again);
    try testing.expect(run.reads.holds(character));
    try testing.expectEqual(@as(u32, 1), run.reads.waiting_len);
    run.reads.tick(1, wall);
    run.planTicked(parts.Part.fleet.scope(), @as(u64, 1) << parts.Part.fleet.feature());
    _ = run.reads.onFetched(reads.refreshTag(0), 100, 1, wall);
    run.done(1);
    try testing.expectEqual(parts.Part.fleet.routeOf(), run.esi.last.?.params.route);
    run.check();
}
