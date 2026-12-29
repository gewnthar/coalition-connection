//! The ESI request queue (roadmap core 22): every ESI request waits here, and goes to the
//! outgoing pool in a fixed order, within fixed bounds.
//!
//! Job:
//!   Take requests from callers, each with the tag its answer comes back under, as the
//!   Postgres driver does. Two lanes: live, for a pilot waiting on a page, and background.
//!   Live goes first, but after `esi_live_streak_max` live requests in a row a waiting
//!   background one goes; inside a lane, first come, first served. At most
//!   `esi_requests_out_max` requests hold a pool slot at once, so logins, mail and the key
//!   fetch always find one. Each request has a deadline from when it was queued; past it
//!   the caller gets `error.DeadlinePassed`, and a reply that still comes is dropped and
//!   its buffer freed.
//!
//!   ESI's rate limits (src/esi/limits.zig) decide which waiting request may go: inside a
//!   lane the oldest one they let through goes first. Every answer, even one whose caller
//!   gave up, teaches them what it says. A 5xx, no answer, a 429 or a 420 puts the request
//!   back in its lane, in its place by deadline, to go again when the limits say.
//!
//!   A request carries the access token its caller holds (none on a public route). The
//!   queue copies it, writes it into the request each time it goes out, and wipes both
//!   copies: the entry's as soon as the request ends, the request buffer's as soon as the
//!   pool hands it back.
//!
//!   A caller ends its request one of three ways: it takes an error answer; it takes an
//!   answer with a response and calls `release` once it has read the body; or it calls
//!   `cancel` (it gave up), after which no answer for that ticket ever comes.
//!
//! Generic over the outgoing side (`comptime Outgoing: type`, with
//! `submit(tag: u64, tls.Request) error{PoolFull}!void`), so the simulator drives it with
//! a scripted pool. Results come back through `onDone` under the tag given to `submit`:
//! bit 63 set, an entry's generation and its index, so the loop can tell them from the
//! other tags in its ready queue.
//!
//! Inputs:
//!   Requests (route.Params, a lane and a tag); the monotonic time; pool results.
//!
//! Outputs:
//!   Pool submissions; answers by tag; `counts`.
//!
//! Limits (src/constants.zig):
//!   esi_queue_open_max, esi_requests_out_max, esi_live_deadline_ns,
//!   esi_background_deadline_ns, esi_live_streak_max, esi_response_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const tls = @import("../net/tls.zig");
const route = @import("route.zig");
const answer = @import("answer.zig");
const rate = @import("limits.zig");

pub const open_max = constants.esi_queue_open_max;
pub const out_max = constants.esi_requests_out_max;
pub const response_size_max = constants.esi_response_size_max;
pub const live_deadline_ns = constants.esi_live_deadline_ns;
pub const background_deadline_ns = constants.esi_background_deadline_ns;
pub const live_streak_max = constants.esi_live_streak_max;

/// Every open request, plus the entries a cancelled or expired request still holds while
/// its reply is out.
pub const entries_max: u32 = open_max + out_max;

/// Bit 63 marks a pool tag as the queue's.
pub const tag_marker: u64 = 1 << 63;

const rate_expires_ahead_max_s: i64 = constants.esi_expires_ahead_max_s;
/// A pool tag is the marker, then the generation, then the entry's index in these low bits.
pub const index_bits: u6 = 16;

const none: u16 = std.math.maxInt(u16);
const no_buffer: u8 = std.math.maxInt(u8);

comptime {
    // An entry keeps its ETag's length in a u8.
    assert(route.etag_size_max <= std.math.maxInt(u8));
    assert(entries_max < none);
    assert(out_max < no_buffer);
    assert(out_max <= open_max);
}

pub const Lane = rate.Lane;

/// An entry's generation: 47 bits, the room left in a pool tag beside the marker and the
/// index. Even one entry reused 10,000 times a second takes over 400 years to wrap, so a
/// ticket or tag held across reuses never names the new request.
pub const Generation = u47;

/// An entry's body: the 32-bit IDs or the item IDs it sends, in the same memory.
const Body = extern union { ids: [route.ids_max]u32, items: [route.items_max]u64 };

comptime {
    assert(@sizeOf(Body) == @max(route.ids_max * 4, route.items_max * 8));
}

pub const Ticket = struct { index: u16, generation: Generation };

pub const EnqueueError = route.ParamError || error{
    /// The caller's stored copy has not expired: asking again before Expires is banned.
    TooEarly,
    /// `esi_queue_open_max` requests are open.
    QueueFull,
};

pub const AnswerError = tls.FetchError || answer.Error || error{
    /// The request's deadline passed before its reply came.
    DeadlinePassed,
};

pub const Answer = struct {
    tag: u64,
    ticket: Ticket,
    /// A response's body points into the queue's buffer until `release`.
    result: AnswerError!answer.Response,
};

/// One request out: its bytes and its reply. Startup memory: the memory table's rows.
pub const Buffers = struct {
    request: [route.request_size_max]u8,
    response: [response_size_max]u8,
};

/// What the caller stored from its last read of the same route, subject and page.
pub const Stored = struct {
    /// The stored Expires, in Unix seconds; 0 when nothing is stored.
    expires: i64 = 0,
    /// The caller's wall clock now, in Unix seconds.
    wall: i64 = 0,
};

pub const Request = struct {
    tag: u64,
    lane: Lane,
    params: route.Params,
    stored: Stored = .{},
};

pub const Counts = struct {
    enqueued: u64 = 0,
    refused_full: u64 = 0,
    /// Requests refused because the caller's stored copy had not expired.
    refused_early: u64 = 0,
    sent: u64 = 0,
    pool_full: u64 = 0,
    answered: u64 = 0,
    deadline: u64 = 0,
    cancelled: u64 = 0,
    /// Replies that came after their deadline or their caller gave up.
    dropped: u64 = 0,
    /// Results under a tag that names no request out.
    stray: u64 = 0,
    /// Requests put back in their lane to go again.
    retried: u64 = 0,
};

const Entry = struct {
    generation: Generation = 0,
    used: bool = false,
    /// The caller still holds the ticket: not cancelled, not ended by an answer.
    alive: bool = false,
    /// Counted in `open`: alive, or its answer still waits in `ready`.
    counted: bool = false,
    linked: bool = false,
    at_pool: bool = false,
    in_ready: bool = false,
    answered: bool = false,
    taken: bool = false,
    lane: Lane = .live,
    params: route.Params = .{ .route = .affiliation },
    tag: u64 = 0,
    deadline: u64 = 0,
    prev: u16 = none,
    next: u16 = none,
    buffer: u8 = no_buffer,
    token_len: u16 = 0,
    etag_len: u8 = 0,
    /// The cursor's bytes kept in `Queue.cursors`; 0 for none.
    cursor_len: u8 = 0,
    /// A project's UUID is kept in `Queue.projects`.
    project: bool = false,
    /// Retries made that count toward `esi_retries_max`.
    retries: u8 = 0,
    /// A retry waits in its lane until this time.
    not_before: u64 = 0,
    /// What the rate limits hold for the request while it is out.
    charge: rate.Charge = .{},
    result: AnswerError!answer.Response = error.DeadlinePassed,
};

const List = struct { head: u16 = none, tail: u16 = none, len: u32 = 0 };

pub fn Queue(comptime Outgoing: type) type {
    return struct {
        const Self = @This();

        outgoing: *Outgoing,
        buffers: *[out_max]Buffers,
        buffer_entry: [out_max]u16,
        entries: [entries_max]Entry,
        tokens: [entries_max][route.token_size_max]u8,
        etags: [entries_max][route.etag_size_max]u8,
        cursors: [entries_max][route.cursor_size_max]u8,
        projects: [entries_max][route.uuid_size]u8,
        ids: [entries_max]Body,
        free: [entries_max]u16,
        free_len: u32,
        lanes: [2]List,
        ready: [open_max]Ticket,
        ready_head: u32,
        ready_len: u32,
        open: u32,
        out: u32,
        live_streak: u32,
        last_now: u64,
        counts: Counts,
        limits: rate.Limits,

        /// Sets up the queue in place: it is too large to copy. Startup only.
        pub fn init(self: *Self, outgoing: *Outgoing, buffers: *[out_max]Buffers) void {
            self.outgoing = outgoing;
            self.buffers = buffers;
            self.buffer_entry = @splat(none);
            self.entries = @splat(.{});
            @memset(std.mem.sliceAsBytes(&self.tokens), 0);
            @memset(std.mem.sliceAsBytes(&self.etags), 0);
            @memset(std.mem.sliceAsBytes(&self.cursors), 0);
            @memset(std.mem.sliceAsBytes(&self.projects), 0);
            for (&self.free, 0..) |*slot, index| slot.* = @intCast(entries_max - 1 - index);
            self.free_len = entries_max;
            self.lanes = .{ .{}, .{} };
            self.ready_head = 0;
            self.ready_len = 0;
            self.open = 0;
            self.out = 0;
            self.live_streak = 0;
            self.last_now = 0;
            self.counts = .{};
            self.limits.init();
            assert(self.free_len == entries_max);
            assert(self.out == 0);
        }

        /// Queues a request, or refuses it at once, in this order: bad parameters by name,
        /// a stored copy not yet expired with `error.TooEarly`, a full queue with
        /// `error.QueueFull`.
        pub fn enqueue(self: *Self, request: Request, now: u64) EnqueueError!Ticket {
            assert(now >= self.last_now);
            assert(self.open <= open_max);
            self.last_now = now;
            try route.check(request.params);
            // Expires is at most a day ahead when stored: one further off came from a bad
            // row or a clock set back, and refusing on it could stop the route for good.
            const ahead = request.stored.expires -| request.stored.wall;
            if (ahead > 0 and ahead <= rate_expires_ahead_max_s) {
                self.counts.refused_early += 1;
                return error.TooEarly;
            }
            if (self.open == open_max) {
                self.counts.refused_full += 1;
                return error.QueueFull;
            }
            assert(self.free_len > 0);
            self.free_len -= 1;
            const index = self.free[self.free_len];
            const entry = &self.entries[index];
            assert(!entry.used);
            const params = request.params;
            const ids = self.ids[index].ids[0..params.ids.len];
            @memcpy(ids, params.ids);
            const items = self.ids[index].items[0..params.items.len];
            @memcpy(items, params.items);
            const token_len: u16 = if (params.token) |token| @intCast(token.len) else 0;
            if (params.token) |token| @memcpy(self.tokens[index][0..token_len], token);
            const etag_len: u8 = if (params.etag) |etag| @intCast(etag.len) else 0;
            if (params.etag) |etag| @memcpy(self.etags[index][0..etag_len], etag);
            const cursor_len: u8 = if (params.cursor) |cursor| @intCast(cursor.len) else 0;
            if (params.cursor) |cursor| @memcpy(self.cursors[index][0..cursor_len], cursor);
            if (params.project) |project| self.projects[index] = project.*;
            const generation = entry.generation;
            entry.* = .{
                .generation = generation,
                .used = true,
                .alive = true,
                .counted = true,
                .lane = request.lane,
                .params = .{ .route = params.route, .subject = params.subject, .structure = params.structure, .planet = params.planet, .page = params.page, .ids = ids, .items = items },
                .tag = request.tag,
                .deadline = now + if (request.lane == .live) live_deadline_ns else background_deadline_ns,
                .token_len = token_len,
                .etag_len = etag_len,
                .cursor_len = cursor_len,
                .project = params.project != null,
            };
            self.link(index);
            self.open += 1;
            self.counts.enqueued += 1;
            return .{ .index = index, .generation = generation };
        }

        /// The caller gave up: no answer for `ticket` comes after this. A ticket already
        /// ended changes nothing. An answer already waiting keeps its place in `open` until
        /// `nextAnswer` passes over it, so the ready ring can never overflow.
        pub fn cancel(self: *Self, ticket: Ticket) void {
            const entry = self.entryOf(ticket) orelse return;
            assert(entry.used);
            if (!entry.alive) return;
            entry.alive = false;
            if (entry.linked) self.unlink(ticket.index);
            assert(!entry.linked);
            self.counts.cancelled += 1;
            self.settle(ticket.index);
        }

        /// Ends a request whose answer held a response, once the caller has read it. A
        /// ticket that holds no response is the caller's bug, and fails an assertion.
        pub fn release(self: *Self, ticket: Ticket) void {
            const entry = self.entryOf(ticket).?;
            assert(entry.alive and entry.taken);
            assert(entry.buffer != no_buffer);
            entry.alive = false;
            self.settle(ticket.index);
        }

        /// One tick: answer requests past their deadline, then send what the bounds allow.
        pub fn tick(self: *Self, now: u64) void {
            assert(now >= self.last_now);
            self.last_now = now;
            self.expireWaiting(.live, now);
            self.expireWaiting(.background, now);
            self.expireOut(now);
            self.dispatch(now);
            assert(self.out <= out_max);
        }

        /// The pool's result for `tag`. A tag that names no request out is counted and
        /// dropped. Every answer read teaches the rate limits, even one whose caller gave up.
        pub fn onDone(self: *Self, tag: u64, result: tls.FetchError!u32, now: u64) void {
            assert(self.out <= out_max);
            assert(now >= self.last_now);
            self.last_now = now;
            const index = self.indexOfTag(tag) orelse {
                self.counts.stray += 1;
                return;
            };
            const entry = &self.entries[index];
            assert(entry.buffer != no_buffer);
            const buffers = &self.buffers[entry.buffer];
            entry.at_pool = false;
            std.crypto.secureZero(u8, &buffers.request);
            const read: AnswerError!answer.Response = if (result) |length|
                (if (length <= buffers.response.len) answer.read(buffers.response[0..length]) else error.ResponseTooLarge)
            else |err|
                err;
            const caller = rate.callerOf(entry.params);
            if (read) |*response| {
                self.limits.onAnswer(entry.charge, entry.params.route, caller, response, now);
            } else |_| self.limits.onFailure(entry.charge, entry.params.route, caller, now);
            entry.charge = .{};
            if (entry.answered or !entry.alive) {
                self.counts.dropped += 1;
                self.settle(index);
                return;
            }
            // No answer at all (the pool's error) may be tried again; one that can't be
            // read goes to the caller.
            const status: ?u16 = if (read) |response| response.status else |_| null;
            const tried = if (result) |_| status != null else |_| true;
            const verdict: rate.Next = if (tried) rate.next(entry.lane, status, entry.retries, now, entry.deadline) else .deliver;
            switch (verdict) {
                .deliver => {
                    entry.result = read;
                    entry.answered = true;
                    self.pushReady(index);
                },
                .retry_counted => |at| {
                    entry.retries += 1;
                    self.requeue(index, at);
                },
                .retry_after_wait => |at| self.requeue(index, at),
            }
        }

        /// Takes the oldest answer waiting, or null when none is.
        pub fn nextAnswer(self: *Self) ?Answer {
            assert(self.ready_len <= self.open);
            var tries: u32 = 0;
            while (self.ready_len > 0) : (tries += 1) {
                assert(tries < open_max);
                const ticket = self.ready[self.ready_head];
                self.ready_head = (self.ready_head + 1) % open_max;
                self.ready_len -= 1;
                const entry = &self.entries[ticket.index];
                assert(entry.used and entry.in_ready and entry.generation == ticket.generation);
                entry.in_ready = false;
                if (!entry.alive) {
                    self.settle(ticket.index);
                    continue;
                }
                entry.taken = true;
                if (entry.result) |_| {} else |_| entry.alive = false;
                // Read before `settle`, which frees an entry whose error answer was taken.
                const taken: Answer = .{ .tag = entry.tag, .ticket = ticket, .result = entry.result };
                self.counts.answered += 1;
                self.settle(ticket.index);
                return taken;
            }
            return null;
        }

        /// Checks every count against the entries. For tests and the simulator.
        pub fn checkInvariants(self: *const Self) void {
            var open: u32 = 0;
            var used: u32 = 0;
            var ready: u32 = 0;
            var linked = [2]u32{ 0, 0 };
            for (&self.entries) |*entry| {
                used += @intFromBool(entry.used);
                open += @intFromBool(entry.counted);
                ready += @intFromBool(entry.in_ready);
                if (entry.linked) linked[@backingInt(entry.lane)] += 1;
                assert(entry.counted == (entry.alive or entry.in_ready));
                assert(!entry.at_pool or entry.buffer != no_buffer);
            }
            var out: u32 = 0;
            for (self.buffer_entry) |index| out += @intFromBool(index != none);
            assert(open == self.open and open <= open_max);
            assert(ready == self.ready_len);
            assert(used + self.free_len == entries_max);
            assert(out == self.out and out <= out_max);
            assert(linked[0] == self.lanes[0].len and linked[1] == self.lanes[1].len);
            self.checkCharges();
        }

        /// Every request out holds its charge, and nothing else does.
        fn checkCharges(self: *const Self) void {
            var buckets: u32 = 0;
            var probes: u32 = 0;
            for (&self.entries) |*entry| {
                const charged = entry.charge.probe or entry.charge.bucket != rate.Charge.no_bucket;
                assert(!charged or entry.at_pool);
                buckets += @intFromBool(entry.charge.bucket != rate.Charge.no_bucket);
                probes += @intFromBool(entry.charge.probe);
            }
            self.limits.checkInvariants();
            assert(buckets == self.limits.bucketOut());
            assert(probes == self.limits.probes_out);
        }

        fn entryOf(self: *Self, ticket: Ticket) ?*Entry {
            assert(ticket.index < entries_max);
            const entry = &self.entries[ticket.index];
            if (!entry.used or entry.generation != ticket.generation) return null;
            assert(entry.counted or entry.at_pool);
            return entry;
        }

        fn indexOfTag(self: *Self, tag: u64) ?u16 {
            assert(self.out <= out_max);
            if ((tag & tag_marker) == 0) return null;
            const index = tag & ((1 << index_bits) - 1);
            const generation = (tag >> index_bits) & std.math.maxInt(Generation);
            if (index >= entries_max) return null;
            const entry = &self.entries[@intCast(index)];
            if (!entry.used or !entry.at_pool or entry.generation != generation) return null;
            assert(entry.buffer < out_max);
            assert(self.buffer_entry[entry.buffer] == index);
            return @intCast(index);
        }

        fn poolTag(self: *const Self, index: u16) u64 {
            const entry = &self.entries[index];
            assert(entry.used and entry.at_pool);
            assert(index < entries_max);
            return tag_marker | (@as(u64, entry.generation) << index_bits) | index;
        }

        /// Puts an entry in its lane, in its place by deadline: a new request goes last,
        /// a retry back among the requests queued around when it was.
        fn link(self: *Self, index: u16) void {
            const entry = &self.entries[index];
            assert(!entry.linked);
            const list = &self.lanes[@backingInt(entry.lane)];
            var after = list.tail;
            var steps: u32 = 0;
            while (after != none and self.entries[after].deadline > entry.deadline) : (steps += 1) {
                assert(steps < list.len);
                after = self.entries[after].prev;
            }
            entry.prev = after;
            entry.next = if (after == none) list.head else self.entries[after].next;
            if (after == none) list.head = index else self.entries[after].next = index;
            if (entry.next == none) list.tail = index else self.entries[entry.next].prev = index;
            list.len += 1;
            entry.linked = true;
            assert(list.len <= entries_max);
        }

        /// A request out goes back to its lane to go again from `at`, and frees its buffer.
        fn requeue(self: *Self, index: u16, at: u64) void {
            const entry = &self.entries[index];
            assert(entry.alive and !entry.at_pool and !entry.answered);
            assert(self.buffer_entry[entry.buffer] == index);
            self.buffer_entry[entry.buffer] = none;
            entry.buffer = no_buffer;
            self.out -= 1;
            entry.not_before = at;
            self.link(index);
            self.counts.retried += 1;
        }

        fn unlink(self: *Self, index: u16) void {
            const entry = &self.entries[index];
            assert(entry.linked);
            const list = &self.lanes[@backingInt(entry.lane)];
            assert(list.len > 0);
            if (entry.prev == none) list.head = entry.next else self.entries[entry.prev].next = entry.next;
            if (entry.next == none) list.tail = entry.prev else self.entries[entry.next].prev = entry.prev;
            list.len -= 1;
            entry.prev = none;
            entry.next = none;
            entry.linked = false;
        }

        fn pushReady(self: *Self, index: u16) void {
            const entry = &self.entries[index];
            assert(entry.alive and entry.answered and !entry.in_ready);
            assert(self.ready_len < self.open);
            self.ready[(self.ready_head + self.ready_len) % open_max] = .{ .index = index, .generation = entry.generation };
            self.ready_len += 1;
            entry.in_ready = true;
        }

        /// After any change to an entry: stop counting it once it is neither alive nor
        /// waiting to be taken, free its buffer once neither the caller nor the pool can
        /// read it, and free it once nothing holds it.
        fn settle(self: *Self, index: u16) void {
            const entry = &self.entries[index];
            assert(entry.used);
            if (entry.counted and !entry.alive and !entry.in_ready) {
                entry.counted = false;
                self.open -= 1;
            }
            if (!entry.alive and !entry.at_pool and entry.buffer != no_buffer) {
                assert(self.buffer_entry[entry.buffer] == index);
                self.buffer_entry[entry.buffer] = none;
                entry.buffer = no_buffer;
                self.out -= 1;
            }
            if (entry.counted or entry.at_pool or entry.linked) return;
            assert(entry.buffer == no_buffer);
            assert(!entry.charge.probe and entry.charge.bucket == rate.Charge.no_bucket);
            std.crypto.secureZero(u8, self.tokens[index][0..entry.token_len]);
            const generation = entry.generation +% 1;
            entry.* = .{ .generation = generation };
            self.free[self.free_len] = index;
            self.free_len += 1;
        }

        fn expireWaiting(self: *Self, lane: Lane, now: u64) void {
            const list = &self.lanes[@backingInt(lane)];
            var expired: u32 = 0;
            while (list.head != none) : (expired += 1) {
                assert(expired < open_max);
                const index = list.head;
                const entry = &self.entries[index];
                assert(entry.alive and entry.lane == lane);
                // One deadline per lane and a clock that never runs back: the head is the
                // first to expire.
                if (now < entry.deadline) break;
                self.unlink(index);
                std.crypto.secureZero(u8, self.tokens[index][0..entry.token_len]);
                entry.result = error.DeadlinePassed;
                entry.answered = true;
                self.counts.deadline += 1;
                self.pushReady(index);
            }
        }

        fn expireOut(self: *Self, now: u64) void {
            assert(now >= self.last_now);
            for (self.buffer_entry) |index| {
                if (index == none) continue;
                const entry = &self.entries[index];
                assert(entry.buffer != no_buffer);
                if (!entry.at_pool or entry.answered or !entry.alive) continue;
                if (now < entry.deadline) continue;
                entry.result = error.DeadlinePassed;
                entry.answered = true;
                self.counts.deadline += 1;
                self.pushReady(index);
            }
        }

        fn dispatch(self: *Self, now: u64) void {
            var sends: u32 = 0;
            while (self.out < out_max) : (sends += 1) {
                assert(sends < out_max);
                const index = self.pick(now) orelse return;
                const lane = self.entries[index].lane;
                assert(now < self.entries[index].deadline);
                if (!self.send(index, now)) return;
                self.live_streak = if (lane == .live) @min(self.live_streak + 1, live_streak_max) else 0;
            }
        }

        /// The request to send next: live first, but after `live_streak_max` live ones in
        /// a row a background one that may go.
        fn pick(self: *Self, now: u64) ?u16 {
            assert(self.live_streak <= live_streak_max);
            assert(self.lanes[0].len + self.lanes[1].len <= open_max);
            const live = self.firstAllowed(.live, now);
            const background = self.firstAllowed(.background, now);
            if (live != none and (self.live_streak < live_streak_max or background == none)) return live;
            if (background != none) return background;
            return null;
        }

        /// The oldest request in `lane` that the rate limits let go now, or `none`.
        fn firstAllowed(self: *Self, lane: Lane, now: u64) u16 {
            const list = &self.lanes[@backingInt(lane)];
            var index = list.head;
            var steps: u32 = 0;
            while (index != none) : (steps += 1) {
                assert(steps < list.len);
                const entry = &self.entries[index];
                assert(entry.linked and entry.lane == lane);
                if (now >= entry.not_before and
                    self.limits.allowed(entry.params.route, rate.callerOf(entry.params), lane, now)) return index;
                index = entry.next;
            }
            return none;
        }

        /// Writes the request into a free buffer and hands it to the pool; false when the
        /// pool is full, leaving the request in its lane.
        fn send(self: *Self, index: u16, now: u64) bool {
            const entry = &self.entries[index];
            assert(entry.linked and entry.alive);
            assert(self.out < out_max);
            const buffer: u8 = @intCast(std.mem.findScalar(u16, &self.buffer_entry, none).?);
            const buffers = &self.buffers[buffer];
            var params = entry.params;
            params.token = if (entry.token_len > 0) self.tokens[index][0..entry.token_len] else null;
            params.etag = if (entry.etag_len > 0) self.etags[index][0..entry.etag_len] else null;
            params.cursor = if (entry.cursor_len > 0) self.cursors[index][0..entry.cursor_len] else null;
            params.project = if (entry.project) &self.projects[index] else null;
            const length = route.write(&buffers.request, params);
            entry.at_pool = true;
            const tag = self.poolTag(index);
            self.outgoing.submit(tag, .{ .host = .esi, .bytes = buffers.request[0..length], .response = &buffers.response }) catch |err| switch (err) {
                error.PoolFull => {
                    entry.at_pool = false;
                    std.crypto.secureZero(u8, buffers.request[0..length]);
                    self.counts.pool_full += 1;
                    return false;
                },
            };
            self.unlink(index);
            entry.charge = self.limits.onSend(entry.params.route, rate.callerOf(entry.params), now);
            entry.buffer = buffer;
            self.buffer_entry[buffer] = index;
            self.out += 1;
            self.counts.sent += 1;
            return true;
        }
    };
}
