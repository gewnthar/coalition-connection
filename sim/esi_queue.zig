//! ESI queue workload for the simulation run.
//!
//! The real ESI request queue (src/esi/queue.zig) runs over a scripted outgoing pool. The
//! pool shares its slots with other users, whose number is drawn each tick, so it refuses
//! now and then; it answers each request after a drawn delay, and in drawn stretches ESI
//! is slow, so replies come past their deadlines. Replies that are due come back in a
//! drawn order: a 200 with a body, a 304, a 503, a malformed reply, a reply too large or
//! a timeout; a 503 or a timeout puts the request back in its lane to go again. Callers
//! queue live and background requests at a drawn pace, with bursts that fill the queue,
//! give up on drawn requests wherever they are, and take answers and release bodies at a
//! drawn pace.
//!
//! Checked as the run goes, against a model of every ticket:
//!   - a refused request comes only when the queue holds `open_max` requests;
//!   - a request goes to the pool only before its deadline, its bytes name its route and
//!     carry a token exactly when the route needs one, and no more than `out_max` are out;
//!   - each answer is for a ticket still held, comes once, under its tag, and names the
//!     deadline only once it has passed;
//!   - the queue's own counts agree with its entries every tick.
//! The run ends by draining: no new requests, every reply comes, and every ticket must
//! have ended exactly once, with the queue empty and every buffer free.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const constants = cc.constants;
const tls = cc.net.tls;
const esi = cc.esi;
const queue = esi.queue;

pub const Error = error{InvariantBroken};

const ticks_total: u32 = 20_000;
const drain_ticks_max: u32 = 20_000;
const tick_ns: u64 = constants.tick_ns;
const pool_slots: u32 = constants.outgoing_requests_max;
/// Most other requests holding pool slots at once.
const others_max: u32 = 12;
/// Most ticks a reply takes, normally and while ESI is slow.
const delay_ticks_max: u32 = 40;
const slow_delay_ticks_max: u32 = 2_000;
const slow_per_mille: u32 = 2;
const slow_ticks_max: u32 = 1_500;
const enqueue_percent: u32 = 60;
const burst_per_mille: u32 = 1;
const burst_max: u32 = 600;
const cancel_percent: u32 = 3;
const take_percent: u32 = 70;
/// Most answers taken in one tick.
const takes_max: u32 = 8;
const release_percent: u32 = 40;

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

pub const Counts = struct {
    trace: u64 = fnv_offset,
    ticks: u64 = 0,
    enqueued: u64 = 0,
    refused_full: u64 = 0,
    sent: u64 = 0,
    pool_full: u64 = 0,
    answered_ok: u64 = 0,
    answered_deadline: u64 = 0,
    answered_error: u64 = 0,
    cancelled: u64 = 0,
    dropped: u64 = 0,
    slow_stretches: u64 = 0,
};

const Ticket = struct {
    held: bool = false,
    generation: queue.Generation = 0,
    tag: u64 = 0,
    deadline: u64 = 0,
    route: esi.route.Route = .affiliation,
    /// An answer with a body was taken; release comes later.
    holding: bool = false,
};

const Pending = struct { tag: u64, due: u32, request: tls.Request };

/// The scripted pool: other users' slots and the queue's requests, answered when due.
const Pool = struct {
    world: *World,
    pending: [pool_slots]Pending = undefined,
    len: u32 = 0,
    others: u32 = 0,

    pub fn submit(pool: *Pool, tag: u64, request: tls.Request) error{PoolFull}!void {
        const w = pool.world;
        assert(pool.len + pool.others <= pool_slots);
        if (pool.len + pool.others == pool_slots) return error.PoolFull;
        if (pool.len == queue.out_max) w.broken = true;
        w.checkSend(tag, request);
        const delay = 1 + w.draw(if (w.tick < w.slow_until) slow_delay_ticks_max else delay_ticks_max);
        pool.pending[pool.len] = .{ .tag = tag, .due = w.tick + delay, .request = request };
        pool.len += 1;
        w.fold(tag);
    }
};

const World = struct {
    random: std.Random.DefaultPrng,
    tick: u32 = 0,
    slow_until: u32 = 0,
    tag_next: u64 = 1,
    broken: bool = false,
    tickets: [queue.entries_max]Ticket = @splat(.{}),
    held: u32 = 0,
    counts: Counts = .{},

    fn draw(w: *World, bound: u32) u32 {
        assert(bound > 0);
        return w.random.random().uintLessThan(u32, bound);
    }

    fn percent(w: *World, value: u32) bool {
        return w.draw(100) < value;
    }

    fn fold(w: *World, value: u64) void {
        w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
    }

    fn now(w: *const World) u64 {
        return @as(u64, w.tick) * tick_ns;
    }

    fn ticketOfTag(w: *World, tag: u64) ?*Ticket {
        const index = tag & ((1 << queue.index_bits) - 1);
        if ((tag & queue.tag_marker) == 0 or index >= queue.entries_max) return null;
        const ticket = &w.tickets[@intCast(index)];
        const generation = (tag >> queue.index_bits) & std.math.maxInt(queue.Generation);
        if (!ticket.held or ticket.generation != generation) return null;
        return ticket;
    }

    fn checkSend(w: *World, tag: u64, request: tls.Request) void {
        const ticket = w.ticketOfTag(tag) orelse {
            w.broken = true;
            return;
        };
        const row = ticket.route.info();
        const method = if (row.method == .post) "POST " else "GET ";
        const named = std.mem.startsWith(u8, request.bytes, method) and
            std.mem.startsWith(u8, request.bytes[method.len..], row.before);
        const bearer = std.mem.find(u8, request.bytes, "Authorization: Bearer ") != null;
        if (w.now() >= ticket.deadline or !named or bearer != row.token or request.host != .esi) w.broken = true;
        w.counts.sent += 1;
    }
};

const Workload = struct {
    world: World,
    pool: Pool,
    buffers: [queue.out_max]queue.Buffers,
    q: queue.Queue(Pool),
};

const ids = [_]u32{ 90000001, 90000002, 98000001 };
const items = [_]u64{ 1_000_000_000_001, std.math.maxInt(i64) };
/// Cursors a projects list may read after: the start, a plain one, and one escaped.
const cursors = [_][]const u8{ "0", "MjAyNg", "a+b/c=" };
const project_id = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0";

fn enqueueOne(wl: *Workload) Error!void {
    const w = &wl.world;
    const lane: queue.Lane = if (w.percent(50)) .live else .background;
    const routes = std.enums.values(esi.route.Route);
    const chosen = routes[w.draw(@intCast(routes.len))];
    const row = chosen.info();
    const params: esi.route.Params = .{
        .route = chosen,
        .subject = if (row.subject != .none) 90000000 + w.draw(1000) else 0,
        .structure = if (row.subject == .structure or row.subject == .den or row.subject == .fleet) @as(u64, 1_035_466_617_946) + w.draw(1000) else 0,
        .planet = if (row.subject == .colony) 40_000_001 + w.draw(1000) else 0,
        .page = if (row.paged) @intCast(1 + w.draw(esi.route.pages_max)) else 0,
        .ids = if (row.body and !row.items) ids[0 .. 1 + w.draw(ids.len)] else &.{},
        .items = if (row.items) &items else &.{},
        .token = if (row.token) "eyJ.sim-token_x" else null,
        .cursor = if (row.cursor) cursors[w.draw(cursors.len)] else null,
        .project = if (row.subject == .project or row.subject == .operation) project_id else null,
    };
    const tag = w.tag_next;
    w.tag_next += 1;
    const open_before = wl.q.open;
    const ticket = wl.q.enqueue(.{ .tag = tag, .lane = lane, .params = params }, w.now()) catch |err| switch (err) {
        error.QueueFull => {
            if (open_before != queue.open_max) return error.InvariantBroken;
            w.counts.refused_full += 1;
            w.fold(0xf);
            return;
        },
        else => return error.InvariantBroken,
    };
    const slot = &w.tickets[ticket.index];
    if (slot.held or open_before == queue.open_max) return error.InvariantBroken;
    const deadline_ns = if (lane == .live) queue.live_deadline_ns else queue.background_deadline_ns;
    slot.* = .{ .held = true, .generation = ticket.generation, .tag = tag, .deadline = w.now() + deadline_ns, .route = chosen };
    w.held += 1;
    w.counts.enqueued += 1;
    w.fold(tag);
}

fn cancelOne(wl: *Workload) void {
    const w = &wl.world;
    const index: u16 = @intCast(w.draw(queue.entries_max));
    const slot = &w.tickets[index];
    // A caller holding a body releases it; giving up is for a request still unanswered.
    if (!slot.held or slot.holding) return;
    wl.q.cancel(.{ .index = index, .generation = slot.generation });
    w.fold(slot.tag ^ 0xc);
    slot.* = .{};
    w.held -= 1;
    w.counts.cancelled += 1;
}

fn takeAnswer(wl: *Workload) Error!void {
    const w = &wl.world;
    const got = wl.q.nextAnswer() orelse return;
    const slot = &w.tickets[got.ticket.index];
    if (!slot.held or slot.holding or slot.generation != got.ticket.generation or slot.tag != got.tag) return error.InvariantBroken;
    if (got.result) |response| {
        if (response.status != 200 and response.status != 304 and response.status != 503) return error.InvariantBroken;
        slot.holding = true;
        w.counts.answered_ok += 1;
        w.fold(got.tag ^ response.status);
        return;
    } else |err| {
        if (err == error.DeadlinePassed) {
            if (w.now() < slot.deadline) return error.InvariantBroken;
            w.counts.answered_deadline += 1;
        } else w.counts.answered_error += 1;
        w.fold(got.tag ^ std.hash.Wyhash.hash(0, @errorName(err)));
    }
    slot.held = false;
    w.held -= 1;
}

fn releaseSome(wl: *Workload) void {
    const w = &wl.world;
    for (&w.tickets, 0..) |*slot, index| {
        if (!slot.held or !slot.holding or !w.percent(release_percent)) continue;
        wl.q.release(.{ .index = @intCast(index), .generation = slot.generation });
        slot.held = false;
        slot.holding = false;
        w.held -= 1;
        w.fold(slot.tag ^ 0x7);
    }
}

const replies = [_][]const u8{
    "HTTP/1.1 200 OK\r\nX-Ratelimit-Group: char-detail\r\nX-Ratelimit-Remaining: 140\r\nContent-Length: 9\r\n\r\n{\"a\":125}",
    "HTTP/1.1 304 Not Modified\r\nETag: \"e1\"\r\nContent-Length: 0\r\n\r\n",
    "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n",
    "HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\ncut",
};

/// Answers due requests, each with even odds this tick, so they come back out of order.
fn answerDue(wl: *Workload, all: bool) void {
    const w = &wl.world;
    const pool = &wl.pool;
    var at: u32 = 0;
    while (at < pool.len) {
        const pending = pool.pending[at];
        if (pending.due > w.tick or (!all and w.percent(50))) {
            at += 1;
            continue;
        }
        pool.len -= 1;
        pool.pending[at] = pool.pending[pool.len];
        const pick = w.draw(10);
        const result: tls.FetchError!u32 = switch (pick) {
            0 => error.Timeout,
            1 => error.ResponseTooLarge,
            else => blk: {
                // Mostly a 200; then a 304, a 503 and a reply cut short.
                const text = replies[if (pick >= 5) 0 else pick - 1];
                @memcpy(pending.request.response[0..text.len], text);
                break :blk @intCast(text.len);
            },
        };
        w.fold(pending.tag ^ pick);
        wl.q.onDone(pending.tag, result, w.now());
        // The request, and the token in it, is wiped as soon as the pool hands it back.
        if (!std.mem.allEqual(u8, pending.request.bytes, 0)) w.broken = true;
    }
}

fn step(wl: *Workload) Error!void {
    const w = &wl.world;
    if (w.tick >= w.slow_until and w.draw(1000) < slow_per_mille) {
        w.slow_until = w.tick + 1 + w.draw(slow_ticks_max);
        w.counts.slow_stretches += 1;
    }
    wl.pool.others = w.draw(others_max + 1);
    if (wl.pool.others + wl.pool.len > pool_slots) wl.pool.others = pool_slots - wl.pool.len;
    answerDue(wl, false);
    const burst: u32 = if (w.draw(1000) < burst_per_mille) 1 + w.draw(burst_max) else @intFromBool(w.percent(enqueue_percent));
    for (0..burst) |_| try enqueueOne(wl);
    if (w.percent(cancel_percent)) cancelOne(wl);
    wl.q.tick(w.now());
    for (0..takes_max) |_| {
        if (!w.percent(take_percent)) break;
        try takeAnswer(wl);
    }
    releaseSome(wl);
    wl.q.checkInvariants();
    if (w.broken) return error.InvariantBroken;
    w.tick += 1;
}

fn drain(wl: *Workload) Error!void {
    const w = &wl.world;
    var ticks: u32 = 0;
    while (w.held > 0 or wl.pool.len > 0) : (ticks += 1) {
        if (ticks == drain_ticks_max) return error.InvariantBroken;
        wl.pool.others = 0;
        answerDue(wl, true);
        wl.q.tick(w.now());
        for (0..queue.open_max) |_| {
            if (wl.q.ready_len == 0) break;
            try takeAnswer(wl);
        }
        for (&w.tickets, 0..) |*slot, index| {
            if (!slot.held or !slot.holding) continue;
            wl.q.release(.{ .index = @intCast(index), .generation = slot.generation });
            slot.* = .{};
            w.held -= 1;
        }
        wl.q.checkInvariants();
        if (w.broken) return error.InvariantBroken;
        w.tick += 1;
    }
    if (wl.q.open != 0 or wl.q.out != 0 or wl.q.free_len != queue.entries_max) return error.InvariantBroken;
}

fn runOnce(seed: u64, wl: *Workload) Error!Counts {
    wl.world = .{ .random = std.Random.DefaultPrng.init(seed) };
    wl.pool = .{ .world = &wl.world };
    wl.q.init(&wl.pool, &wl.buffers);
    // Rate limits have their own workload (sim/esi_limits.zig): here no route has a bucket
    // until an answer names one.
    for (std.enums.values(esi.route.Route)) |r| wl.q.limits.assumeNoBucket(r);
    while (wl.world.tick < ticks_total) try step(wl);
    try drain(wl);
    const c = &wl.q.counts;
    wl.world.counts.ticks = wl.world.tick;
    wl.world.counts.pool_full = c.pool_full;
    wl.world.counts.dropped = c.dropped;
    if (c.sent != wl.world.counts.sent or c.refused_full != wl.world.counts.refused_full) return error.InvariantBroken;
    return wl.world.counts;
}

pub fn run(seed: u64) Error!Counts {
    // The queue and its buffers are far too large for the stack.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    assert(counts.enqueued > 0);
    return counts;
}
