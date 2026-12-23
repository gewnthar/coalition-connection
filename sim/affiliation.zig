//! Affiliation sweep workload for the simulation run.
//!
//! The real affiliation sweep (src/esi/affiliation_sweep.zig) runs through the real ESI
//! queue (src/esi/queue.zig) over a scripted outgoing pool that plays ESI, and stores into
//! a model of the characters table that runs each job after a drawn delay, as Postgres
//! would. Characters are linked (due at once), removed, and change corporation, alliance
//! or faction at a drawn pace, also while requests are out. Some IDs ESI refuses, which
//! refuses their whole batch with a 400; some it leaves out of a good answer.
//!
//! The run alternates storms and calms. In a storm ESI answers 503s, loses answers,
//! Postgres fails jobs, and the process restarts now and then (the sweep and the queue
//! start over; a job out may or may not have been committed). A calm has none of these.
//!
//! Checked as the run goes:
//!   - no character is asked about before it is due;
//!   - a removed character is never asked about by a batch read after its removal, and a
//!     store never brings its row back;
//!   - in a calm, every character due when it began is settled (stored, or put off a day)
//!     within a bound worked out from how many were due and how many of them ESI refuses:
//!     each batch either settles all its characters or isolates one refused ID;
//!   - the queue's own counts agree with its entries every tick.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const tls = cc.net.tls;
const esi = cc.esi;
const queue = esi.queue;
const affiliation = esi.affiliation;
const sweep_type = esi.affiliation_sweep;

pub const Error = error{InvariantBroken};

/// One tick is a second here: the sweep's waits are seconds to a day.
const tick_ns: u64 = std.time.ns_per_s;
const ticks_total: u32 = 8 * 3_600;
const storm_ticks: u32 = 1_200;
const calm_ticks: u32 = 4_000;
const characters_max: u32 = 4_000;
const characters_start: u32 = 2_500;
const id_base: u32 = 90_000_000;
/// The wall clock at tick 0, in Unix seconds, for Expires.
const wall_base: i64 = 1_800_000_000;
const link_percent: u32 = 3;
const remove_percent: u32 = 1;
const change_percent: u32 = 8;
const bad_per_mille: u32 = 2;
const omitted_per_mille: u32 = 1;
const reply_ticks_max: u32 = 3;
const store_ticks_max: u32 = 2;
const unavailable_percent: u32 = 15;
const lost_percent: u32 = 10;
const store_failure_percent: u32 = 10;
const restart_per_mille: u32 = 3;
/// A restart while a store job is out, which may or may not have been committed.
const restart_in_job_per_mille: u32 = 20;
/// A character in a request just sent is removed, or changes corporation.
const touch_percent: u32 = 30;
const pending_max: u32 = 32;
/// Ticks before a lost answer's timeout: past the queue's background deadline.
const lost_ticks: u32 = queue.background_deadline_ns / tick_ns + 10;

const due_s: u64 = affiliation.due_s;
const retry_s: u64 = affiliation.retry_s;
const interval_s: u64 = sweep_type.interval_ns / std.time.ns_per_s;
const failure_wait_s: u64 = sweep_type.failure_wait_ns / std.time.ns_per_s;
/// The longest one batch can take: the wait before it, its read, then every request with
/// its reply, the queue's tick, a store and a postpone.
const batch_ticks_max: u64 = interval_s + store_ticks_max + 1 +
    sweep_type.requests_max * (reply_ticks_max + 1 + 2 * (store_ticks_max + 1));

comptime {
    assert(interval_s * std.time.ns_per_s == sweep_type.interval_ns);
    assert(characters_start <= characters_max);
    assert(id_base + characters_max <= affiliation.id_max);
}

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

pub const Counts = struct {
    links: u64 = 0,
    removals: u64 = 0,
    changes: u64 = 0,
    requests: u64 = 0,
    answered_200: u64 = 0,
    refused: u64 = 0,
    unavailable: u64 = 0,
    lost: u64 = 0,
    store_failures: u64 = 0,
    restarts: u64 = 0,
    restarts_committed: u64 = 0,
    stored: u64 = 0,
    postponed: u64 = 0,
    stores_of_removed: u64 = 0,
    cut_short: u64 = 0,
    failures: u64 = 0,
    calms_checked: u64 = 0,
    calm_due_max: u64 = 0,
    trace: u64 = fnv_offset,
};

const Character = struct {
    exists: bool = false,
    linked: bool = false,
    removed_at: u64 = 0,
    due_at: u64 = 0,
    settled_at: u64 = 0,
    /// What ESI knows.
    corporation_id: u32 = 0,
    alliance_id: u32 = 0,
    faction_id: u32 = 0,
    bad: bool = false,
    omitted: bool = false,
    /// What the table holds.
    stored_corporation_id: u32 = 0,
};

const Pending = struct { tag: u64, request: tls.Request, ready: u32, lost: bool };

const Pool = struct {
    world: *World,
    pending: [pending_max]Pending = undefined,
    len: u32 = 0,

    pub fn submit(pool: *Pool, tag: u64, request: tls.Request) error{PoolFull}!void {
        assert(request.bytes.len > 0);
        if (pool.len == pending_max) return error.PoolFull;
        const w = pool.world;
        w.onAsked(request.bytes);
        // A lost answer times out only past the queue's deadline, which ends it first.
        const lost = w.phase == .storm and !w.outage() and w.chance(lost_percent);
        const delay = if (lost) lost_ticks else 1 + w.draw(reply_ticks_max);
        pool.pending[pool.len] = .{ .tag = tag, .request = request, .ready = w.tick + delay, .lost = lost };
        pool.len += 1;
    }
};

const Job = union(enum) { none, read: *[affiliation.ids_max]u32, store: Stored, postpone: []const u32 };
const Stored = struct { list: [affiliation.ids_max]affiliation.Affiliation, len: u32, expires: ?i64 };

const Store = struct {
    world: *World,
    job: Job = .none,
    ready: u32 = 0,

    pub fn submit(store: *Store, job: sweep_type.Job, now: u64) error{Busy}!void {
        assert(now == store.world.now());
        if (store.job != .none) return error.Busy;
        store.ready = store.world.tick + 1 + store.world.draw(store_ticks_max);
        switch (job) {
            .read => |batch| store.job = .{ .read = batch },
            .postpone => |ids| store.job = .{ .postpone = ids },
            .store => |answer| {
                store.job = .{ .store = .{ .list = undefined, .len = @intCast(answer.affiliations.len), .expires = answer.expires } };
                @memcpy(store.job.store.list[0..answer.affiliations.len], answer.affiliations);
            },
        }
    }
};

const Phase = enum { storm, calm };

const World = struct {
    random: std.Random.DefaultPrng,
    tick: u32,
    phase: Phase,
    phase_end: u32,
    characters: [characters_max]Character,
    count: u32,
    last_read_at: u64,
    calm_start: u64,
    calm_check_at: u64,
    calm_due: [characters_max]u16,
    calm_due_len: u32,
    broken: bool,
    counts: Counts,
    order: [characters_max]u16,
    asked: [affiliation.ids_max]u32,

    fn draw(w: *World, below: u32) u32 {
        assert(below > 0);
        return w.random.random().uintLessThan(u32, below);
    }

    fn chance(w: *World, percent: u32) bool {
        assert(percent <= 100);
        return w.draw(100) < percent;
    }

    fn chanceMille(w: *World, per_mille: u32) bool {
        assert(per_mille <= 1000);
        return w.draw(1000) < per_mille;
    }

    fn now(w: *const World) u64 {
        return @as(u64, w.tick) * tick_ns + 1;
    }

    fn fold(w: *World, value: u64) void {
        w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
    }

    fn fail(w: *World, comptime what: []const u8, args: anytype) void {
        if (!w.broken) std.debug.print("sim: affiliation: " ++ what ++ "\n", args);
        w.broken = true;
    }

    fn slotOf(id: u32) ?u32 {
        if (id < id_base or id >= id_base + characters_max) return null;
        return id - id_base;
    }

    fn link(w: *World) void {
        if (w.count == characters_max) return;
        const c = &w.characters[w.count];
        c.* = .{ .exists = true, .linked = true, .due_at = w.now(), .corporation_id = 1_000_000 + w.draw(50) };
        if (w.chance(30)) c.alliance_id = 99_000_000 + w.draw(20);
        if (w.chance(10)) c.faction_id = 500_001 + w.draw(4);
        c.bad = w.chanceMille(bad_per_mille);
        c.omitted = !c.bad and w.chanceMille(omitted_per_mille);
        w.count += 1;
        w.counts.links += 1;
        w.fold(w.count);
    }

    /// Checks one request as it goes out: every character in it is due, and none was
    /// removed before the batch it came from was read.
    fn onAsked(w: *World, bytes: []const u8) void {
        const body = bytes[(std.mem.find(u8, bytes, "\r\n\r\n") orelse return w.fail("no body", .{})) + 4 ..];
        var parts = std.mem.splitScalar(u8, body[1 .. body.len - 1], ',');
        var n: u32 = 0;
        while (parts.next()) |part| : (n += 1) {
            assert(n < affiliation.ids_max);
            const id = std.fmt.parseInt(u32, part, 10) catch return w.fail("bad id text", .{});
            const slot = slotOf(id) orelse return w.fail("unknown id {d}", .{id});
            const c = &w.characters[slot];
            if (c.exists and c.due_at > w.now()) w.fail("{d} asked about before it is due", .{id});
            if (!c.exists and c.removed_at <= w.last_read_at) w.fail("{d} asked about after its removal", .{id});
            w.asked[n] = slot;
        }
        // While the request is out, the pilot removes one of its characters, or one moves.
        const c = &w.characters[w.asked[w.draw(n)]];
        if (c.exists and w.chance(touch_percent)) {
            if (w.chance(50)) {
                c.exists = false;
                c.removed_at = w.now();
                w.counts.removals += 1;
            } else {
                c.corporation_id = 1_000_000 + w.draw(50);
                w.counts.changes += 1;
            }
        }
        w.counts.requests += 1;
        w.fold(n);
    }

    /// ESI is down: the first storm, and the second half of every storm after it, so a
    /// calm begins with characters waiting.
    fn outage(w: *const World) bool {
        return w.phase == .storm and (w.tick < storm_ticks or w.phase_end - w.tick < storm_ticks / 2);
    }
};

const Workload = struct {
    world: World,
    pool: Pool,
    store: Store,
    buffers: [queue.out_max]queue.Buffers,
    q: queue.Queue(Pool),
    sweep: sweep_type.Sweep(Store, queue.Queue(Pool)),
};

fn start(wl: *Workload) void {
    wl.pool = .{ .world = &wl.world };
    wl.store = .{ .world = &wl.world };
    wl.q.init(&wl.pool, &wl.buffers);
    // The rate limits have their own workload: here no route has a bucket until an answer
    // names one.
    wl.q.limits.assumeNoBucket(.affiliation);
    wl.sweep.init(&wl.store, &wl.q, wl.world.now());
}

/// The process restarts: a store job out may have been committed; nothing else survives.
fn restart(wl: *Workload) void {
    const w = &wl.world;
    w.counts.restarts += 1;
    if (wl.store.job != .none and w.chance(50)) {
        w.counts.restarts_committed += 1;
        apply(wl);
    }
    absorb(wl);
    start(wl);
    w.fold(0x5e57);
}

/// Adds the sweep's counts, which start over with it, to the run's.
fn absorb(wl: *Workload) void {
    const c = &wl.sweep.counts;
    const w = &wl.world;
    w.counts.stored += c.stored;
    w.counts.postponed += c.postponed;
    w.counts.cut_short += c.cut_short;
    w.counts.failures += c.failures;
}

fn worldEvents(w: *World) void {
    if (w.chance(link_percent)) w.link();
    if (w.count > 0 and w.chance(remove_percent)) {
        const c = &w.characters[w.draw(w.count)];
        if (c.exists) {
            c.exists = false;
            c.removed_at = w.now();
            w.counts.removals += 1;
        }
    }
    if (w.count > 0 and w.chance(change_percent)) {
        const c = &w.characters[w.draw(w.count)];
        c.corporation_id = 1_000_000 + w.draw(50);
        c.alliance_id = if (w.chance(30)) 99_000_000 + w.draw(20) else 0;
        w.counts.changes += 1;
    }
}

/// Writes ESI's reply to `ids` into `out`, as the world stands now.
fn replyTo(w: *World, bytes: []const u8, out: []u8) u32 {
    const body = bytes[std.mem.find(u8, bytes, "\r\n\r\n").? + 4 ..];
    var json: [affiliation.ids_max * 96]u8 = undefined;
    var at: usize = 1;
    json[0] = '[';
    var parts = std.mem.splitScalar(u8, body[1 .. body.len - 1], ',');
    var first = true;
    var bad = false;
    while (parts.next()) |part| {
        const id = std.fmt.parseInt(u32, part, 10) catch unreachable;
        const c = &w.characters[World.slotOf(id).?];
        bad = bad or c.bad;
        if (c.omitted) continue;
        const sep: []const u8 = if (first) "" else ",";
        first = false;
        const written = std.fmt.bufPrint(json[at..], "{s}{{\"character_id\":{d},\"corporation_id\":{d}", .{ sep, id, c.corporation_id }) catch unreachable;
        at += written.len;
        if (c.alliance_id != 0) at += (std.fmt.bufPrint(json[at..], ",\"alliance_id\":{d}", .{c.alliance_id}) catch unreachable).len;
        if (c.faction_id != 0) at += (std.fmt.bufPrint(json[at..], ",\"faction_id\":{d}", .{c.faction_id}) catch unreachable).len;
        json[at] = '}';
        at += 1;
    }
    json[at] = ']';
    at += 1;
    if (bad) {
        w.counts.refused += 1;
        const text = "HTTP/1.1 400 Bad Request\r\nContent-Length: 2\r\n\r\n{}";
        @memcpy(out[0..text.len], text);
        return text.len;
    }
    w.counts.answered_200 += 1;
    var date: [29]u8 = undefined;
    httpDate(wall_base + @as(i64, w.tick) + w.draw(2 * 3_600), &date);
    const head = std.fmt.bufPrint(out, "HTTP/1.1 200 OK\r\nExpires: {s}\r\nContent-Length: {d}\r\n\r\n", .{ &date, at }) catch unreachable;
    @memcpy(out[head.len..][0..at], json[0..at]);
    return @intCast(head.len + at);
}

fn httpDate(unix: i64, out: *[29]u8) void {
    const days = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(unix) };
    const day = seconds.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const time = seconds.getDaySeconds();
    _ = std.fmt.bufPrint(out, "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        days[day.day % 7],      month_day.day_index + 1,   months[month_day.month.numeric() - 1], year_day.year,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// Hands back every reply that is due, in submission order.
fn deliver(wl: *Workload) void {
    const w = &wl.world;
    var at: u32 = 0;
    while (at < wl.pool.len) {
        const p = wl.pool.pending[at];
        if (p.ready > w.tick) {
            at += 1;
            continue;
        }
        wl.pool.pending[at] = wl.pool.pending[wl.pool.len - 1];
        wl.pool.len -= 1;
        if (p.lost) {
            w.counts.lost += 1;
            wl.q.onDone(p.tag, error.Timeout, w.now());
        } else if (w.outage() or (w.phase == .storm and w.chance(unavailable_percent))) {
            w.counts.unavailable += 1;
            const text = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n";
            @memcpy(p.request.response[0..text.len], text);
            wl.q.onDone(p.tag, text.len, w.now());
        } else {
            wl.q.onDone(p.tag, replyTo(w, p.request.bytes, p.request.response), w.now());
        }
        w.fold(p.tag);
    }
}

/// Runs the store's job as Postgres would, now.
fn apply(wl: *Workload) void {
    const w = &wl.world;
    switch (wl.store.job) {
        .none => unreachable,
        .read => |batch| _ = readDue(w, batch),
        .postpone => |ids| for (ids) |id| {
            const c = &w.characters[World.slotOf(id).?];
            if (!c.exists) continue;
            c.due_at = w.now() + retry_s * tick_ns;
            c.settled_at = w.now();
        },
        .store => |*stored| {
            const wall_now = wall_base + @as(i64, w.tick);
            const ahead: u64 = if (stored.expires) |at| @intCast(std.math.clamp(at - wall_now, @as(i64, due_s), @as(i64, retry_s))) else due_s;
            for (stored.list[0..stored.len]) |item| {
                const c = &w.characters[World.slotOf(item.character_id).?];
                if (!c.exists) {
                    w.counts.stores_of_removed += 1;
                    continue;
                }
                c.stored_corporation_id = item.corporation_id;
                c.due_at = w.now() + ahead * tick_ns;
                c.settled_at = w.now();
            }
        },
    }
    wl.store.job = .none;
}

/// The model's `DueBatch`: due characters, longest waiting first, up to the limit.
fn readDue(w: *World, batch: *[affiliation.ids_max]u32) u32 {
    var len: u32 = 0;
    for (w.characters[0..w.count], 0..) |*c, slot| {
        if (c.exists and c.due_at <= w.now()) {
            w.order[len] = @intCast(slot);
            len += 1;
        }
    }
    std.sort.heap(u16, w.order[0..len], w, lessDue);
    const taken = @min(len, affiliation.ids_max);
    for (w.order[0..taken], batch[0..taken]) |slot, *id| id.* = id_base + slot;
    w.last_read_at = w.now();
    return taken;
}

fn lessDue(w: *World, a: u16, b: u16) bool {
    const due_a = w.characters[a].due_at;
    const due_b = w.characters[b].due_at;
    return due_a < due_b or (due_a == due_b and a < b);
}

fn finishJob(wl: *Workload) void {
    const w = &wl.world;
    if (wl.store.job == .none or wl.store.ready > w.tick) return;
    if (w.phase == .storm and w.chance(store_failure_percent)) {
        w.counts.store_failures += 1;
        wl.store.job = .none;
        wl.sweep.onStored(error.StoreFailed, w.now());
        return;
    }
    const count: u32 = switch (wl.store.job) {
        .read => |batch| readDue(w, batch),
        else => 0,
    };
    if (wl.store.job != .read) apply(wl) else wl.store.job = .none;
    wl.sweep.onStored(count, w.now());
    w.fold(count);
}

fn beginCalm(wl: *Workload) void {
    const w = &wl.world;
    w.calm_start = w.now();
    w.calm_due_len = 0;
    var bad: u64 = 0;
    for (w.characters[0..w.count], 0..) |*c, slot| {
        if (!c.exists or c.due_at > w.now()) continue;
        w.calm_due[w.calm_due_len] = @intCast(slot);
        w.calm_due_len += 1;
        bad += @intFromBool(c.bad);
    }
    // A batch out from the storm, then a failure's wait; then each batch settles up to a
    // full batch or isolates one refused ID.
    const batches: u64 = 2 + (w.calm_due_len + affiliation.ids_max - 1) / affiliation.ids_max;
    w.calm_check_at = w.now() + (failure_wait_s + (batches + bad) * batch_ticks_max) * tick_ns;
    w.counts.calm_due_max = @max(w.counts.calm_due_max, w.calm_due_len);
}

fn checkCalm(w: *World) void {
    for (w.calm_due[0..w.calm_due_len]) |slot| {
        const c = &w.characters[slot];
        if (c.exists and c.settled_at < w.calm_start) w.fail("{d} due at a calm's start, still unsettled", .{id_base + slot});
    }
    w.counts.calms_checked += 1;
    w.calm_due_len = 0;
}

fn step(wl: *Workload) Error!void {
    const w = &wl.world;
    if (w.tick == w.phase_end) {
        w.phase = if (w.phase == .storm) .calm else .storm;
        w.phase_end = w.tick + if (w.phase == .storm) storm_ticks else calm_ticks;
        if (w.phase == .calm) beginCalm(wl);
    }
    worldEvents(w);
    if (w.phase == .storm and w.chanceMille(restart_per_mille)) restart(wl);
    if (w.phase == .storm and wl.store.job != .none and w.chanceMille(restart_in_job_per_mille)) restart(wl);
    deliver(wl);
    wl.q.tick(w.now());
    var taken: u32 = 0;
    while (wl.q.nextAnswer()) |answer| : (taken += 1) {
        assert(taken < queue.open_max);
        if (answer.tag != sweep_type.esi_tag) w.fail("answer under tag {x}", .{answer.tag});
        wl.sweep.onAnswer(answer, w.now());
    }
    wl.sweep.tick(w.now());
    finishJob(wl);
    wl.q.checkInvariants();
    if (w.phase == .calm and w.calm_due_len > 0 and w.now() >= w.calm_check_at) checkCalm(w);
    w.tick += 1;
    if (w.broken) return error.InvariantBroken;
}

fn runOnce(seed: u64, wl: *Workload) Error!Counts {
    const w = &wl.world;
    w.random = .init(seed);
    w.tick = 0;
    w.phase = .storm;
    w.phase_end = storm_ticks;
    w.count = 0;
    w.last_read_at = 0;
    w.calm_due_len = 0;
    w.broken = false;
    w.counts = .{};
    for (0..characters_start) |_| w.link();
    start(wl);
    while (w.tick < ticks_total) try step(wl);
    absorb(wl);
    if (w.counts.calms_checked == 0 or w.counts.answered_200 == 0) return error.InvariantBroken;
    return w.counts;
}

pub fn run(seed: u64) Error!Counts {
    // The workload holds the queue and its buffers: keep it off the stack.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    return counts;
}
