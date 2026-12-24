//! Name sweep workload for the simulation run.
//!
//! The real name sweep (src/esi/names_sweep.zig, on src/esi/id_sweep.zig) runs through the
//! real ESI queue (src/esi/queue.zig) over a scripted outgoing pool that plays POST
//! /universe/names, and stores into a model of eve_names and the rows that use IDs, which
//! runs each job after a drawn delay, as Postgres would. Rows start using IDs (each due at
//! once) and stop using them at a drawn pace, also while requests are out, and ESI renames
//! now and then. Some IDs ESI refuses, which makes their whole batch a 404; some it leaves
//! out of a good answer.
//!
//! The run alternates storms and calms. In a storm ESI answers 503s, loses answers,
//! Postgres fails jobs, and the process restarts now and then (the sweep and the queue
//! start over; a job out may or may not have been committed). A calm has none of these.
//!
//! Checked as the run goes:
//!   - no ID is asked about before it is due: unnamed, or named `names_due_s` ago, or put
//!     off `names_retry_s` ago;
//!   - an ID no row uses is never asked about by a batch read after it stopped being used;
//!   - every name stored is one ESI gave for that ID;
//!   - in a calm, every ID due when it began is settled (stored, or put off a day) within a
//!     bound worked out from how many were due and how many of them ESI refuses;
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
const names = esi.names;
const sweep_type = esi.names_sweep;

pub const Error = error{InvariantBroken};

/// One tick is a second here; at the end of each calm the clock jumps `skip_s` once nothing
/// is out, so the run covers more than `names_due_s` and names come due again.
const tick_ns: u64 = std.time.ns_per_s;
const ticks_total: u32 = 8 * 3_600;
const skip_s: u64 = 7 * 86_400;
const storm_ticks: u32 = 1_200;
const calm_ticks: u32 = 4_000;
const ids_total: u32 = 4_000;
const ids_start: u32 = 2_500;
const renames_max: u32 = 9;
const id_base: u32 = 30_000_000;
const use_percent: u32 = 3;
const unuse_percent: u32 = 1;
const rename_percent: u32 = 2;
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
/// An ID in a request just sent stops being used, or is renamed.
const touch_percent: u32 = 30;
const pending_max: u32 = 32;
/// Ticks before a lost answer's timeout: past the queue's background deadline.
const lost_ticks: u32 = queue.background_deadline_ns / tick_ns + 10;

const due_s: u64 = names.due_s;
const skips_needed: u64 = due_s / skip_s + 1;
const retry_s: u64 = names.retry_s;
const interval_s: u64 = sweep_type.interval_ns / std.time.ns_per_s;
const failure_wait_s: u64 = sweep_type.failure_wait_ns / std.time.ns_per_s;
/// The longest one batch can take: the wait before it, its read, then every request with
/// its reply, the queue's tick, a store and a postpone.
const batch_ticks_max: u64 = interval_s + store_ticks_max + 1 +
    sweep_type.requests_max * (reply_ticks_max + 1 + 2 * (store_ticks_max + 1));

comptime {
    assert(interval_s * std.time.ns_per_s == sweep_type.interval_ns);
    assert(ids_start <= ids_total);
    assert(id_base + ids_total <= names.id_max);
    // The calms' jumps must carry the run past `due_s` for names to come due again.
    assert(ticks_total / (storm_ticks + calm_ticks) >= skips_needed);
}

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

pub const Counts = struct {
    uses: u64 = 0,
    unuses: u64 = 0,
    renames: u64 = 0,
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
    stores_of_unused: u64 = 0,
    /// Names read again after `due_s`.
    rereads: u64 = 0,
    skips: u64 = 0,
    cut_short: u64 = 0,
    failures: u64 = 0,
    calms_checked: u64 = 0,
    calm_due_max: u64 = 0,
    trace: u64 = fnv_offset,
};

const Id = struct {
    exists: bool = false,
    used: bool = false,
    unused_at: u64 = 0,
    due_at: u64 = 0,
    settled_at: u64 = 0,
    /// What ESI knows: the name's version, 0 to `renames_max`.
    version: u32 = 0,
    bad: bool = false,
    omitted: bool = false,
    /// What eve_names holds: whether a name is stored, and its version.
    named: bool = false,
    stored_version: u32 = 0,
    stored_at: u64 = 0,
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

const Job = union(enum) { none, read: *[names.ids_max]u32, store: Stored, postpone: []const u32 };
const Stored = struct { list: [names.ids_max]names.Name, len: u32 };

const Store = struct {
    world: *World,
    job: Job = .none,
    ready: u32 = 0,

    pub fn submit(store: *Store, job: sweep_type.Job, now: u64) error{Busy}!void {
        assert(now == store.world.now());
        if (store.job != .none) return error.Busy;
        // The real store's bounds: a store or a postpone of 1 to `ids_max`, each ID in range.
        switch (job) {
            .read => {},
            .postpone => |ids| store.world.checkIds(ids),
            .store => |answer| if (answer.items.len == 0 or answer.items.len > names.ids_max) store.world.fail("store of {d} names", .{answer.items.len}),
        }
        store.ready = store.world.tick + 1 + store.world.draw(store_ticks_max);
        switch (job) {
            .read => |batch| store.job = .{ .read = batch },
            .postpone => |ids| store.job = .{ .postpone = ids },
            .store => |answer| {
                store.job = .{ .store = .{ .list = undefined, .len = @intCast(answer.items.len) } };
                @memcpy(store.job.store.list[0..answer.items.len], answer.items);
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
    ids: [ids_total]Id,
    count: u32,
    last_read_at: u64,
    skipped_ns: u64,
    skip_pending: bool,
    calm_start: u64,
    calm_check_at: u64,
    calm_due: [ids_total]u16,
    calm_due_len: u32,
    broken: bool,
    counts: Counts,
    order: [ids_total]u16,
    asked: [names.ids_max]u32,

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
        return @as(u64, w.tick) * tick_ns + w.skipped_ns + 1;
    }

    fn fold(w: *World, value: u64) void {
        w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
    }

    fn fail(w: *World, comptime what: []const u8, args: anytype) void {
        if (!w.broken) std.debug.print("sim: names: " ++ what ++ "\n", args);
        w.broken = true;
    }

    /// The checks the real store's `writeIds` makes.
    fn checkIds(w: *World, ids: []const u32) void {
        if (ids.len == 0 or ids.len > names.ids_max) return w.fail("postpone of {d} IDs", .{ids.len});
        for (ids) |id| if (id == 0 or id > names.id_max) return w.fail("postpone of ID {d}", .{id});
    }

    fn slotOf(id: u32) ?u32 {
        if (id < id_base or id >= id_base + ids_total) return null;
        return id - id_base;
    }

    fn use(w: *World) void {
        if (w.count == ids_total) return;
        const c = &w.ids[w.count];
        c.* = .{ .exists = true, .used = true, .due_at = w.now() };
        c.bad = w.chanceMille(bad_per_mille);
        c.omitted = !c.bad and w.chanceMille(omitted_per_mille);
        w.count += 1;
        w.counts.uses += 1;
        w.fold(w.count);
    }

    /// No row uses the ID any more; a later row may use it again, due as it stood.
    fn unuse(w: *World, c: *Id) void {
        if (!c.exists) return;
        c.exists = false;
        c.unused_at = w.now();
        w.counts.unuses += 1;
    }

    fn rename(w: *World, c: *Id) void {
        if (c.version == renames_max) return;
        c.version += 1;
        w.counts.renames += 1;
    }

    /// Checks one request as it goes out: every ID in it is due, and none stopped being
    /// used before the batch it came from was read.
    fn onAsked(w: *World, bytes: []const u8) void {
        const body = bytes[(std.mem.find(u8, bytes, "\r\n\r\n") orelse return w.fail("no body", .{})) + 4 ..];
        var parts = std.mem.splitScalar(u8, body[1 .. body.len - 1], ',');
        var n: u32 = 0;
        while (parts.next()) |part| : (n += 1) {
            assert(n < names.ids_max);
            const id = std.fmt.parseInt(u32, part, 10) catch return w.fail("bad id text", .{});
            const slot = slotOf(id) orelse return w.fail("unknown id {d}", .{id});
            const c = &w.ids[slot];
            if (c.exists and c.due_at > w.now()) w.fail("{d} asked about before it is due", .{id});
            if (!c.exists and c.unused_at <= w.last_read_at) w.fail("{d} asked about after it was last used", .{id});
            w.asked[n] = slot;
        }
        // While the request is out, a row stops using one of its IDs, or ESI renames one.
        const c = &w.ids[w.asked[w.draw(n)]];
        if (c.exists and w.chance(touch_percent)) {
            if (w.chance(50)) w.unuse(c) else w.rename(c);
        }
        w.counts.requests += 1;
        w.fold(n);
    }

    /// ESI is down: the first storm, and the second half of every storm after it, so a
    /// calm begins with IDs waiting.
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
    wl.q.limits.assumeNoBucket(.names);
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
    if (w.chance(use_percent)) w.use();
    if (w.count > 0 and w.chance(unuse_percent)) w.unuse(&w.ids[w.draw(w.count)]);
    if (w.count > 0 and w.chance(unuse_percent)) {
        // A row uses an ID again: due as eve_names left it.
        const c = &w.ids[w.draw(w.count)];
        if (!c.exists) {
            c.exists = true;
            w.counts.uses += 1;
        }
    }
    if (w.count > 0 and w.chance(rename_percent)) w.rename(&w.ids[w.draw(w.count)]);
}

/// The name ESI gives an ID at a version: it names both, so a mix-up shows.
fn nameOf(id: u32, version: u32, out: *[32]u8) []const u8 {
    assert(version <= renames_max);
    return std.fmt.bufPrint(out, "Place {d}, v{d}", .{ id, version }) catch unreachable;
}

/// Writes ESI's reply to the request into `out`, as the world stands now.
fn replyTo(w: *World, bytes: []const u8, out: []u8) u32 {
    const body = bytes[std.mem.find(u8, bytes, "\r\n\r\n").? + 4 ..];
    var json: [names.ids_max * 96]u8 = undefined;
    var at: usize = 1;
    json[0] = '[';
    var parts = std.mem.splitScalar(u8, body[1 .. body.len - 1], ',');
    var first = true;
    var bad = false;
    var n: u32 = 0;
    while (parts.next()) |part| : (n += 1) {
        assert(n < names.ids_max);
        const id = std.fmt.parseInt(u32, part, 10) catch unreachable;
        const c = &w.ids[World.slotOf(id).?];
        bad = bad or c.bad;
        if (c.omitted) continue;
        const sep: []const u8 = if (first) "" else ",";
        first = false;
        var text: [32]u8 = undefined;
        const category: []const u8 = if (id % 3 == 0) "station" else "solar_system";
        const written = std.fmt.bufPrint(json[at..], "{s}{{\"category\":\"{s}\",\"id\":{d},\"name\":\"{s}\"}}", .{ sep, category, id, nameOf(id, c.version, &text) }) catch unreachable;
        at += written.len;
    }
    json[at] = ']';
    at += 1;
    if (bad) {
        w.counts.refused += 1;
        const text = "HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\n\r\n{}";
        @memcpy(out[0..text.len], text);
        return text.len;
    }
    w.counts.answered_200 += 1;
    const head = std.fmt.bufPrint(out, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{at}) catch unreachable;
    @memcpy(out[head.len..][0..at], json[0..at]);
    return @intCast(head.len + at);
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

/// Runs the store's job as Postgres would, now. eve_names keeps rows for IDs no row uses.
fn apply(wl: *Workload) void {
    const w = &wl.world;
    switch (wl.store.job) {
        .none => unreachable,
        .read => |batch| _ = readDue(w, batch),
        .postpone => |ids| for (ids) |id| {
            const c = &w.ids[World.slotOf(id).?];
            c.due_at = w.now() + retry_s * tick_ns;
            c.settled_at = w.now();
        },
        .store => |*stored| for (stored.list[0..stored.len]) |*item| storeOne(w, item),
    }
    wl.store.job = .none;
}

fn storeOne(w: *World, item: *const names.Name) void {
    const c = &w.ids[World.slotOf(item.id).?];
    if (!c.exists) w.counts.stores_of_unused += 1;
    // The name must be one ESI gave this ID: a version it has had.
    var found = false;
    var version: u32 = 0;
    while (version <= c.version) : (version += 1) {
        var text: [32]u8 = undefined;
        if (std.mem.eql(u8, item.slice(), nameOf(item.id, version, &text))) {
            found = true;
            break;
        }
    }
    if (!found) return w.fail("{d} stored a name ESI never gave it", .{item.id});
    if (c.named and w.now() >= c.stored_at + due_s * tick_ns) w.counts.rereads += 1;
    c.named = true;
    c.stored_version = version;
    c.stored_at = w.now();
    c.due_at = w.now() + due_s * tick_ns;
    c.settled_at = w.now();
}

/// The model's `DueBatch`: used IDs that are due, those never asked about first, up to the
/// limit. A never-asked ID's `due_at` is when it was first used, before any stored one's.
fn readDue(w: *World, batch: *[names.ids_max]u32) u32 {
    var len: u32 = 0;
    for (w.ids[0..w.count], 0..) |*c, slot| {
        if (c.exists and c.due_at <= w.now()) {
            w.order[len] = @intCast(slot);
            len += 1;
        }
    }
    std.sort.heap(u16, w.order[0..len], w, lessDue);
    const taken = @min(len, names.ids_max);
    for (w.order[0..taken], batch[0..taken]) |slot, *id| id.* = id_base + slot;
    // The real store's `takeRow` refuses an ID outside ESI's: the model never reads one.
    for (batch[0..taken]) |id| if (id == 0 or id > names.id_max) w.fail("read ID {d}", .{id});
    w.last_read_at = w.now();
    return taken;
}

fn lessDue(w: *World, a: u16, b: u16) bool {
    const id_a = &w.ids[a];
    const id_b = &w.ids[b];
    const fresh_a = !id_a.named and id_a.settled_at == 0;
    const fresh_b = !id_b.named and id_b.settled_at == 0;
    if (fresh_a != fresh_b) return fresh_a;
    return id_a.due_at < id_b.due_at or (id_a.due_at == id_b.due_at and a < b);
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
    for (w.ids[0..w.count], 0..) |*c, slot| {
        if (!c.exists or c.due_at > w.now()) continue;
        w.calm_due[w.calm_due_len] = @intCast(slot);
        w.calm_due_len += 1;
        bad += @intFromBool(c.bad);
    }
    // A batch out from the storm, then a failure's wait; then each batch settles up to a
    // full batch or isolates one refused ID.
    const batches: u64 = 2 + (w.calm_due_len + names.ids_max - 1) / names.ids_max;
    w.calm_check_at = w.now() + (failure_wait_s + (batches + bad) * batch_ticks_max) * tick_ns;
    w.counts.calm_due_max = @max(w.counts.calm_due_max, w.calm_due_len);
}

fn checkCalm(w: *World) void {
    for (w.calm_due[0..w.calm_due_len]) |slot| {
        const c = &w.ids[slot];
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
        if (w.phase == .storm) w.skip_pending = true;
    }
    // The clock jumps only with nothing out, so no wait is cut short.
    if (w.skip_pending and wl.sweep.phase == .idle and wl.pool.len == 0 and wl.store.job == .none) {
        w.skip_pending = false;
        w.skipped_ns += skip_s * tick_ns;
        w.counts.skips += 1;
        w.fold(0x5c1b);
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
    w.skipped_ns = 0;
    w.skip_pending = false;
    w.calm_due_len = 0;
    w.broken = false;
    w.counts = .{};
    for (0..ids_start) |_| w.use();
    start(wl);
    while (w.tick < ticks_total) try step(wl);
    absorb(wl);
    if (w.counts.calms_checked == 0 or w.counts.answered_200 == 0) return error.InvariantBroken;
    if (w.counts.skips < skips_needed or w.counts.rereads == 0) return error.InvariantBroken;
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
