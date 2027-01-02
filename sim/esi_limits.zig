//! ESI rate-limit workload for the simulation run.
//!
//! The real ESI queue (src/esi/queue.zig), with its rate limits (src/esi/limits.zig),
//! runs over a scripted ESI that keeps CCP's floating windows itself: one ledger per
//! rate-limit group and caller, each answer charging it (2 for a 2xx, 1 for a 3xx, 5 for
//! a 4xx other than 429, none for a 5xx) and its headers telling the truth about what is
//! left. Character routes share three groups, a structure's has a fourth; the affiliation route has none and reports
//! the older error limit instead. Callers queue live and background requests for a few
//! characters at a drawn pace, cancel some, and take every answer at once.
//!
//! Faults, drawn as the run goes: stretches where every answer is a 503; timeouts; a 404
//! now and then; a 520; a 420 with or without its reset; an error limit at the floor; a
//! 429 the client did not earn, with a Retry-After of 0, 7, 99999, "abc" or nothing; and
//! stretches where the rate-limit headers go missing. Half the timeouts come after ESI
//! handled the request and charged it.
//!
//! Checked as the run goes:
//!   - the client never earns a 429: no answer charges a ledger past its limit;
//!   - nothing goes while ESI has said to wait: a bucket closed by a 429, the error limit
//!     or a 420, or a route held by a 520 for that character;
//!   - each answer is for a ticket still held, comes once, and a deadline answer only
//!     once the deadline has passed; at most `out_max` requests are out;
//!   - the queue's and the limits' own counts agree with their entries every tick.
//! The run ends by draining: no new requests, and every ticket must have ended exactly
//! once, with the queue empty. The workload runs twice per seed: both runs must match.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const esi = cc.esi;
const queue = esi.queue;
const route = esi.route;
const tls = cc.net.tls;

pub const Error = error{InvariantBroken};

const DEBUG = false;
const tick_ns: u64 = 100 * std.time.ns_per_ms;
const ns = std.time.ns_per_s;
const ticks_total: u32 = 9_000;
const drain_ticks_max: u32 = 2_000;
const characters: u64 = 4;
const groups: u32 = 8;
/// Each group's limit, as the headers say it.
const limit_text = "30/1m";
const limit_count: u32 = 30;
const window_ns: u64 = 60 * ns;
/// Charges one ledger keeps: more than a window can hold at a cost of at least 1.
const ledger_max: u32 = 64;
const delay_ticks_max: u32 = 30;
const pool_slots: u32 = 32;
const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

const group_names = [groups][]const u8{ "char-detail", "char-location", "char-wallet", "universe", "corp-project", "char-industry", "char-structure", "char-activity" };
const odd_waits = [_]?[]const u8{ "0", "7", "99999", "abc", null };

pub const Counts = struct {
    trace: u64 = fnv_offset,
    enqueued: u64 = 0,
    refused_full: u64 = 0,
    sent: u64 = 0,
    answered: u64 = 0,
    cancelled: u64 = 0,
    retried: u64 = 0,
    unavailable_stretches: u64 = 0,
    missing_stretches: u64 = 0,
    injected_429: u64 = 0,
    stops_420: u64 = 0,
    floor_stops: u64 = 0,
    waits_520: u64 = 0,
    timeouts: u64 = 0,
    deadline: u64 = 0,
};

const Ticket = struct {
    held: bool = false,
    generation: queue.Generation = 0,
    deadline: u64 = 0,
    route: route.Route = .affiliation,
    caller: u64 = 0,
};

const Pending = struct { tag: u64, due: u32, request: tls.Request, route: route.Route, caller: u64 };

/// One ledger: the charges inside the floating window.
const Ledger = struct {
    at: [ledger_max]u64 = @splat(0),
    cost: [ledger_max]u8 = @splat(0),
    next: u32 = 0,

    fn used(l: *const Ledger, now: u64) u32 {
        var total: u32 = 0;
        for (l.at, l.cost) |at, cost| {
            if (cost > 0 and now < at + window_ns) total += cost;
        }
        return total;
    }

    fn charge(l: *Ledger, now: u64, cost: u8) void {
        l.at[l.next] = now;
        l.cost[l.next] = cost;
        l.next = (l.next + 1) % ledger_max;
    }
};

const Pool = struct {
    world: *World,
    pending: [pool_slots]Pending = undefined,
    len: u32 = 0,

    pub fn submit(pool: *Pool, tag: u64, request: tls.Request) error{PoolFull}!void {
        const w = pool.world;
        if (pool.len == pool_slots) return error.PoolFull;
        if (pool.len == queue.out_max) w.fail("more than out_max out");
        w.checkSend(tag);
        const ticket = w.ticketOfTag(tag) orelse return error.PoolFull;
        pool.pending[pool.len] = .{
            .tag = tag,
            .due = w.tick + 1 + w.draw(delay_ticks_max),
            .request = request,
            .route = ticket.route,
            .caller = ticket.caller,
        };
        pool.len += 1;
        w.fold(tag);
    }
};

const World = struct {
    random: std.Random.DefaultPrng,
    tick: u32 = 0,
    broken: bool = false,
    tag_next: u64 = 1,
    tickets: [queue.entries_max]Ticket = @splat(.{}),
    held: u32 = 0,
    ledgers: [groups][characters + 1]Ledger = @splat(@splat(.{})),
    /// What ESI has told the client to wait for, by bucket, for everything, and by route.
    closed_until: [groups][characters + 1]u64 = @splat(@splat(0)),
    stop_until: u64 = 0,
    route_until: [route_count][characters + 1]u64 = @splat(@splat(0)),
    /// Routes an answer has named the group of. Until then the client can't know which
    /// bucket a route's request draws on, so its rule lets one go while that bucket is closed.
    route_named: [route_count]bool = @splat(false),
    unavailable_until: u32 = 0,
    missing_until: u32 = 0,
    counts: Counts = .{},

    fn draw(w: *World, bound: u32) u32 {
        assert(bound > 0);
        return w.random.random().uintLessThan(u32, bound);
    }

    fn percent(w: *World, per_mille: u32) bool {
        return w.draw(1000) < per_mille;
    }

    fn fail(w: *World, comptime why: []const u8) void {
        if (!w.broken) std.debug.print("sim: esi limits broken at tick {d}: {s}\n", .{ w.tick, why });
        w.broken = true;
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

    /// Nothing goes while ESI has said to wait, nor past its deadline.
    fn checkSend(w: *World, tag: u64) void {
        w.counts.sent += 1;
        // A request whose caller gave up never goes again.
        const ticket = w.ticketOfTag(tag) orelse {
            w.fail("a send for no held ticket");
            return;
        };
        const t = w.now();
        if (t >= ticket.deadline or t < w.stop_until) w.fail("a send past its deadline or in an error stop");
        if (t < w.route_until[@backingInt(ticket.route)][ticket.caller]) w.fail("a send while a 520 holds the route");
        if (groupOf(ticket.route)) |group| {
            if (w.route_named[@backingInt(ticket.route)] and t < w.closed_until[group][ticket.caller]) w.fail("a send while a 429 closes the bucket");
        }
    }
};

const route_count = std.enums.values(route.Route).len;

fn groupOf(r: route.Route) ?u32 {
    return switch (r) {
        .affiliation => null,
        .skills, .skillqueue => 0,
        .location, .ship => 1,
        // A route of its own: the client learns its group from its first answer, so its
        // first request may go while another group's bucket is closed.
        .structure => 3,
        // The projects' list and details share a group of their own, as ESI's spec says.
        .corporation_projects, .corporation_project => 4,
        // Industry jobs have a group of their own too.
        .industry_jobs => 5,
        // The dens' list and details share a group, and the operations' another, as ESI's
        // spec gives each its own tokens.
        .dens, .den => 6,
        .den_operations, .den_operation => 7,
        else => 2,
    };
}

fn costOf(status: u16) u8 {
    return switch (status) {
        200...299 => 2,
        300...399 => 1,
        429 => 0,
        400...428, 430...499 => 5,
        else => 0,
    };
}

const Workload = struct {
    world: World,
    pool: Pool,
    buffers: [queue.out_max]queue.Buffers,
    q: queue.Queue(Pool),
};

fn enqueueOne(wl: *Workload) Error!void {
    const w = &wl.world;
    const routes = std.enums.values(route.Route);
    const r = routes[w.draw(routes.len)];
    const info = r.info();
    const caller: u64 = if (info.token) 1 + w.draw(characters) else 0;
    const lane: queue.Lane = if (w.percent(300)) .live else .background;
    const tag = w.tag_next;
    w.tag_next += 1;
    const params: route.Params = .{
        .route = r,
        .subject = @intCast(caller),
        .structure = if (info.subject == .structure or info.subject == .den or info.subject == .fleet) 1_035_466_617_946 else 0,
        .planet = if (info.subject == .colony) 40_000_002 else 0,
        .page = if (info.paged) 1 else 0,
        .ids = if (info.body and !info.items) &.{ 90000001, 90000002 } else &.{},
        .items = if (info.items) &.{1_000_000_000_001} else &.{},
        .token = if (info.token) "tok.en" else null,
        .cursor = if (info.cursor) "0" else null,
        .project = if (info.subject == .project or info.subject == .operation) "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0" else null,
    };
    const ticket = wl.q.enqueue(.{ .tag = tag, .lane = lane, .params = params }, w.now()) catch |err| switch (err) {
        error.QueueFull => {
            w.counts.refused_full += 1;
            return;
        },
        else => return error.InvariantBroken,
    };
    const slot = &w.tickets[ticket.index];
    if (slot.held) return error.InvariantBroken;
    const deadline = w.now() + if (lane == .live) queue.live_deadline_ns else queue.background_deadline_ns;
    slot.* = .{ .held = true, .generation = ticket.generation, .deadline = deadline, .route = r, .caller = caller };
    w.held += 1;
    w.counts.enqueued += 1;
    w.fold(tag);
}

fn cancelOne(wl: *Workload) void {
    const w = &wl.world;
    const start = w.draw(queue.entries_max);
    for (0..queue.entries_max) |offset| {
        const index: u16 = @intCast((start + offset) % queue.entries_max);
        const slot = &w.tickets[index];
        if (!slot.held) continue;
        wl.q.cancel(.{ .index = index, .generation = slot.generation });
        slot.held = false;
        w.held -= 1;
        w.counts.cancelled += 1;
        w.fold(index);
        return;
    }
}

/// Takes every answer waiting, checking each against its ticket, and releases bodies.
fn takeAnswers(wl: *Workload) void {
    const w = &wl.world;
    for (0..queue.open_max) |_| {
        const got = wl.q.nextAnswer() orelse return;
        const slot = &w.tickets[got.ticket.index];
        if (!slot.held or slot.generation != got.ticket.generation) {
            w.fail("an answer for no held ticket");
            return;
        }
        if (got.result) |_| {
            wl.q.release(got.ticket);
        } else |err| {
            if (err == error.DeadlinePassed) {
                if (w.now() < slot.deadline) w.fail("a deadline answer before the deadline");
                w.counts.deadline += 1;
            }
        }
        slot.held = false;
        w.held -= 1;
        w.counts.answered += 1;
        w.fold(got.tag);
    }
}

fn pickStatus(w: *World, bucketed: bool) u16 {
    if (w.tick < w.unavailable_until) return 503;
    const roll = w.draw(1000);
    if (roll < 10) return 520;
    if (roll < 13) return 420;
    if (roll < 40 and bucketed) return 429;
    if (roll < 90) return 404;
    if (roll < 190) return 304;
    return 200;
}

/// ESI answers one request: charges its ledger, notes every wait it asks for, and writes
/// the reply into the request's buffer.
fn reply(w: *World, pending: Pending) tls.FetchError!u32 {
    if (w.percent(20)) {
        // Lost on the way back, half the time after ESI handled and charged it.
        w.counts.timeouts += 1;
        if (DEBUG) std.debug.print("DBG t={d} timeout r={t} c={d}\n", .{ w.tick, pending.route, pending.caller });
        if (groupOf(pending.route)) |g| {
            if (w.percent(500)) chargeLedger(w, &w.ledgers[g][pending.caller], 2);
        }
        return error.Timeout;
    }
    const t = w.now();
    const group = groupOf(pending.route);
    const status = pickStatus(w, group != null);
    var text: std.Io.Writer = .fixed(pending.request.response);
    writeHead(w, &text, pending, status, group) catch return error.ResponseTooLarge;
    if (status == 420) {
        // A route with no bucket already sent its reset, 2 seconds.
        var reset: ?[]const u8 = "2";
        if (group != null) {
            reset = if (w.percent(500)) "3" else null;
            if (reset) |value| text.print("X-ESI-Error-Limit-Reset: {s}\r\n", .{value}) catch return error.ResponseTooLarge;
        }
        w.stop_until = @max(w.stop_until, t + modelWait(reset));
        w.counts.stops_420 += 1;
    }
    if (status == 520) {
        w.route_until[@backingInt(pending.route)][pending.caller] = t + 60 * ns;
        w.counts.waits_520 += 1;
    }
    text.writeAll("Content-Length: 0\r\n\r\n") catch return error.ResponseTooLarge;
    w.fold(status);
    return @intCast(text.end);
}

fn writeHead(w: *World, text: *std.Io.Writer, pending: Pending, status: u16, group: ?u32) std.Io.Writer.Error!void {
    const t = w.now();
    try text.print("HTTP/1.1 {d} X\r\n", .{status});
    const g = group orelse {
        // No bucket: the older error limit, at the floor now and then.
        const floor = w.percent(15);
        try text.print("X-ESI-Error-Limit-Remain: {d}\r\nX-ESI-Error-Limit-Reset: 2\r\n", .{@as(u32, if (floor) 8 else 100)});
        if (floor) {
            w.stop_until = @max(w.stop_until, t + 2 * ns);
            w.counts.floor_stops += 1;
        }
        return;
    };
    const ledger = &w.ledgers[g][pending.caller];
    if (DEBUG and w.tick > 2700) std.debug.print("DBG g={d} c={d} t={d} r={t} st={d} used={d} missing={}\n", .{ g, pending.caller, w.tick, pending.route, status, ledger.used(t), w.tick < w.missing_until });
    chargeLedger(w, ledger, costOf(status));
    // The client learns a route's group from this answer's header, when it has one, and
    // only then can it close that group's bucket on a 429.
    const header = w.tick >= w.missing_until;
    if (header) w.route_named[@backingInt(pending.route)] = true;
    if (status == 429) {
        const wait = odd_waits[w.draw(odd_waits.len)];
        if (wait) |value| try text.print("Retry-After: {s}\r\n", .{value});
        if (w.route_named[@backingInt(pending.route)]) {
            w.closed_until[g][pending.caller] = @max(w.closed_until[g][pending.caller], t + modelWait(wait));
        }
        w.counts.injected_429 += 1;
    }
    if (!header) return;
    const used = ledger.used(t);
    try text.print("X-Ratelimit-Group: {s}\r\nX-Ratelimit-Limit: {s}\r\nX-Ratelimit-Remaining: {d}\r\nX-Ratelimit-Used: {d}\r\n", .{ group_names[g], limit_text, limit_count -| used, used });
}

/// Answers due requests, each with even odds this tick, so they come back out of order.
fn answerDue(wl: *Workload, all: bool) void {
    const w = &wl.world;
    const pool = &wl.pool;
    var at: u32 = 0;
    while (at < pool.len) {
        const pending = pool.pending[at];
        if (pending.due > w.tick or (!all and w.percent(500))) {
            at += 1;
            continue;
        }
        pool.len -= 1;
        pool.pending[at] = pool.pending[pool.len];
        const result = reply(w, pending);
        wl.q.onDone(pending.tag, result, w.now());
        if (!std.mem.allEqual(u8, pending.request.bytes, 0)) w.fail("the request not wiped");
    }
}

fn step(wl: *Workload) Error!void {
    const w = &wl.world;
    if (w.tick >= w.unavailable_until and w.percent(2)) {
        w.unavailable_until = w.tick + 1 + w.draw(40);
        w.counts.unavailable_stretches += 1;
    }
    if (w.tick >= w.missing_until and w.percent(2)) {
        w.missing_until = w.tick + 1 + w.draw(100);
        w.counts.missing_stretches += 1;
    }
    answerDue(wl, false);
    const burst: u32 = if (w.percent(3)) 1 + w.draw(queue.open_max) else @intFromBool(w.percent(400));
    for (0..burst) |_| try enqueueOne(wl);
    if (w.percent(10)) cancelOne(wl);
    wl.q.tick(w.now());
    takeAnswers(wl);
    wl.q.checkInvariants();
    if (w.broken) return error.InvariantBroken;
    w.tick += 1;
}

fn drain(wl: *Workload) Error!void {
    const w = &wl.world;
    var ticks: u32 = 0;
    while (w.held > 0 or wl.pool.len > 0) : (ticks += 1) {
        if (ticks == drain_ticks_max) return error.InvariantBroken;
        answerDue(wl, true);
        wl.q.tick(w.now());
        takeAnswers(wl);
        wl.q.checkInvariants();
        if (w.broken) return error.InvariantBroken;
        w.tick += 1;
    }
    if (wl.q.open != 0 or wl.q.out != 0 or wl.q.free_len != queue.entries_max) return error.InvariantBroken;
}

fn runOnce(seed: u64, wl: *Workload) Error!Counts {
    wl.world = .{ .random = std.Random.DefaultPrng.init(seed ^ 0x11e1_7a7e) };
    wl.pool = .{ .world = &wl.world };
    wl.q.init(&wl.pool, &wl.buffers);
    while (wl.world.tick < ticks_total) try step(wl);
    try drain(wl);
    const c = &wl.q.counts;
    if (c.sent != wl.world.counts.sent) return error.InvariantBroken;
    if (wl.world.counts.answered + wl.world.counts.cancelled != wl.world.counts.enqueued) return error.InvariantBroken;
    wl.world.counts.retried = c.retried;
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

/// The client never earns a 429: no charge may take a ledger past its limit.
fn chargeLedger(w: *World, ledger: *Ledger, cost: u8) void {
    const t = w.now();
    const used = ledger.used(t);
    assert(used <= limit_count or w.broken);
    if (used + cost > limit_count) w.fail("an earned 429");
    if (cost > 0) ledger.charge(t, cost);
    assert(cost <= 5);
}

/// ESI's own reading of a wait: plain digits held to 1 second to an hour, else 60 seconds.
fn modelWait(text: ?[]const u8) u64 {
    const bytes = text orelse return 60 * ns;
    var seconds: u64 = 0;
    if (bytes.len == 0) return 60 * ns;
    for (bytes) |byte| {
        if (byte < '0' or byte > '9') return 60 * ns;
        seconds = @min(3_600, seconds * 10 + (byte - '0'));
    }
    assert(seconds <= 3_600);
    assert(bytes.len > 0);
    return @max(1, seconds) * ns;
}
