//! Industry job alerts' workload for the simulation run.
//!
//! The real sweep (src/esi/online_sweep.zig, with src/alerts/industry_watch.zig's spec)
//! runs over a model of Postgres that applies the claim's rules after a drawn delay: a
//! watch for each character whose person chose industry job alerts, ticked Industry jobs
//! and holds a token (added and deleted as the triggers do, its notes with it); due watches
//! at step judge judged from the stored jobs, all in the one statement; due watches at step
//! read moved to step judge ten minutes on. A model of the read jobs starts each claimed
//! character's background read of its jobs, which stores what ESI lists then, or fails
//! (ESI down), or is refused; a read stores nothing once the character's token or tick is
//! gone. Beside it the real sweep of last times in game runs with a backlog that never
//! ends, sharing the same four slots through the real `SweepShare`.
//!
//! The run alternates storms and calms. In a storm pilots turn the choice, the tick and the
//! token on and off, also while a read runs; jobs start, end, are paused and resumed, and
//! are delivered, also between a read and its judgment; ESI fails reads and refuses some;
//! Postgres fails claims; and the process restarts now and then, at any step. A calm has
//! none of these and lasts longer than a day.
//!
//! Checked as the run goes:
//!   - nobody is told that a job is done when ESI already said otherwise: a told job was
//!     listed as active or ready, its end passed, by a read made since its watch was
//!     claimed, and was not delivered before that read; a refused read is never judged;
//!   - a paused job is never told, and no job is told twice while its character is watched;
//!   - two alerts for one character are at least 30 minutes apart;
//!   - by a calm's end every job done a while ago and still listed is told, or was noted by
//!     its watch's first judgment;
//!   - the sweep's own counts agree every tick.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const sweep_mod = cc.esi.online_sweep;
const online = cc.esi.online;
const watch = cc.alerts.watch;
const industry_watch = cc.alerts.industry_watch;
const Part = cc.esi.character_parts.Part;
const reads_mod = cc.esi.character_reads;
const Status = cc.esi.industry_jobs.Status;

const characters_max: u32 = 12;
const users_max: u32 = 3;
/// Job slots a character's model has: a delivered job's slot takes a new job later.
const slots_max: u32 = 4;
/// Jobs one watch keeps notes of: a judgment forgets those no longer listed, so at most
/// the slots' jobs and those one judgment adds.
const told_max: u32 = 2 * slots_max;
const id_base: u32 = 90_000_000;
const tick_s: i64 = 60;
const tick_ns: u64 = sweep_mod.interval_ns;
const storm_ticks: u32 = 600;
const calm_ticks: u32 = 1_700;
const cycles: u32 = 6;
const store_ticks_max: u32 = 3;
const read_ticks_max: u32 = 20;
const calm_read_ticks_max: u32 = 5;
const day_s: i64 = 86_400;
const hour_s: i64 = 3_600;
const wait_s: i64 = cc.constants.alerts_judge_wait_s;
const cache_s: i64 = industry_watch.cache_s;
const gap_s: i64 = industry_watch.gap_s;
const most_s: i64 = industry_watch.read_gap_max_s - cc.constants.alerts_judge_wait_s;
const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

comptime {
    assert(tick_ns == @as(u64, @intCast(tick_s)) * std.time.ns_per_s);
    assert(@as(i64, calm_ticks) * tick_s > day_s + 2 * hour_s);
    assert(@as(i64, calm_read_ticks_max + 1) * tick_s < wait_s);
    assert(characters_max % users_max == 0);
    assert(cache_s < gap_s and most_s > cache_s);
}

pub const Error = error{InvariantBroken};

pub const Counts = struct {
    claims: u64 = 0,
    claim_failures: u64 = 0,
    claimed: u64 = 0,
    judged: u64 = 0,
    stale: u64 = 0,
    reads_stored: u64 = 0,
    reads_failed: u64 = 0,
    reads_refused: u64 = 0,
    refused_judged: u64 = 0,
    reads_dropped: u64 = 0,
    noted: u64 = 0,
    alerts: u64 = 0,
    jobs_told: u64 = 0,
    held: u64 = 0,
    started: u64 = 0,
    paused: u64 = 0,
    delivered: u64 = 0,
    delivered_before_judging: u64 = 0,
    forgotten: u64 = 0,
    changes: u64 = 0,
    restarts: u64 = 0,
    restarts_committed: u64 = 0,
    online_started: u64 = 0,
    calms_checked: u64 = 0,
    trace: u64 = fnv_offset,
};

/// One job slot as ESI lists it: a job's ID (0 for none), its end and status, and when the
/// pilot delivered it (gone from the list since).
const Job = struct {
    id: u32 = 0,
    ends: i64 = 0,
    status: Status = .active,
    delivered_at: ?i64 = null,

    fn listed(job: Job) bool {
        return job.id != 0 and job.delivered_at == null;
    }

    fn done(job: Job, now: i64) bool {
        assert(now > 0);
        return job.listed() and job.ends <= now and (job.status == .active or job.status == .ready);
    }
};

const Watch = struct {
    judge: bool = false,
    due_at: i64 = 0,
    /// When it was claimed: a judgment reads only what was read since, less ESI's cache.
    claimed_at: i64 = 0,
    /// The watch has judged once (`industry_alert_marks` holds its row).
    judged: bool = false,
    told_at: ?i64 = null,
    /// The jobs it told or noted, as `industry_alert_jobs` holds them.
    told: [told_max]u32 = @splat(0),
    told_len: u32 = 0,

    fn hasTold(held: *const Watch, id: u32) bool {
        assert(id != 0);
        assert(held.told_len <= told_max);
        for (held.told[0..held.told_len]) |t| if (t == id) return true;
        return false;
    }

    fn note(held: *Watch, id: u32) void {
        assert(!held.hasTold(id));
        assert(held.told_len < told_max);
        held.told[held.told_len] = id;
        held.told_len += 1;
    }
};

const Character = struct {
    token: bool = true,
    real: [slots_max]Job = @splat(.{}),
    stored: [slots_max]Job = @splat(.{}),
    read_at: ?i64 = null,
    /// EVE refused the last read: marked until a read is stored, the token granted again,
    /// or the tick goes.
    refused: bool = false,
    watch: ?Watch = null,
    alerts: u32 = 0,
    last_alert_at: ?i64 = null,
};

const Pending = struct { character_id: u32, part: Part, ready: u32 };

const World = struct {
    random: std.Random.DefaultPrng,
    tick: u32,
    calm: bool,
    broken: bool,
    next_id: u32,
    characters: [characters_max]Character,
    chose: [users_max]bool,
    ticked: [users_max]bool,
    counts: Counts,

    fn now(w: *const World) u64 {
        return @as(u64, w.tick + 1) * tick_ns;
    }

    fn wall(w: *const World) i64 {
        return 1_800_000_000 + @as(i64, w.tick) * tick_s;
    }

    fn draw(w: *World, below: u32) u32 {
        assert(below > 0);
        return w.random.random().uintLessThan(u32, below);
    }

    fn chance(w: *World, percent: u32) bool {
        assert(percent <= 100);
        return w.draw(100) < percent;
    }

    fn fold(w: *World, value: u64) void {
        w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
    }

    fn userOf(index: u32) u64 {
        assert(index < characters_max);
        return index % users_max + 1;
    }

    /// Adds and deletes watches as the triggers do; a watch's notes and alerts go with it,
    /// and with the tick the jobs kept.
    fn sync(w: *World) void {
        for (&w.characters, 0..) |*c, i| {
            const user = userOf(@intCast(i)) - 1;
            const wanted = w.chose[user] and w.ticked[user] and c.token;
            if (wanted and c.watch == null) c.watch = .{ .due_at = w.wall() };
            if (!wanted and c.watch != null) {
                w.counts.forgotten += c.alerts;
                c.watch = null;
                c.alerts = 0;
                c.last_alert_at = null;
            }
            if (!w.ticked[user] or !c.token) {
                c.stored = @splat(.{});
                c.read_at = null;
                c.refused = false;
            }
            assert(c.watch != null or c.alerts == 0);
        }
    }
};

/// Plays a claim's store: the same calls as src/esi/online_sweep.zig's `Store`.
fn Store(comptime spec: sweep_mod.Spec) type {
    return struct {
        const Self = @This();
        pub const sweep_spec = spec;
        out: ?*[sweep_mod.claim_max]online.Claimed = null,
        limit: u8 = 0,
        ready: u32 = 0,
        world: *World,

        pub fn submit(s: *Self, out: *[sweep_mod.claim_max]online.Claimed, limit: u8, now: u64) error{Busy}!void {
            assert(now == s.world.now());
            assert(limit <= sweep_mod.claim_max and (limit > 0 or spec.judges));
            if (s.out != null) return error.Busy;
            if (!s.world.calm and s.world.chance(5)) return error.Busy;
            s.* = .{ .world = s.world, .out = out, .limit = limit, .ready = s.world.tick + 1 + s.world.draw(store_ticks_max) };
        }
    };
}

const IndustryStore = Store(sweep_mod.industry_spec);
const OnlineStore = Store(sweep_mod.online_spec);

/// Plays the read jobs' four sweep slots, shared by both sweeps through the real
/// `SweepShare`.
const Reads = struct {
    world: *World,
    share: reads_mod.SweepShare = .{},
    pending: [sweep_mod.claim_max]?Pending = @splat(null),
    /// Jobs taken whose character had a read running, in the order taken.
    waiting: [sweep_mod.claim_max]Pending = undefined,
    waiting_len: u32 = 0,

    pub fn sweepRoom(r: *Reads, part: Part) u32 {
        const free = sweep_mod.claim_max - r.used();
        assert(free <= sweep_mod.claim_max);
        return r.share.room(part, free);
    }

    pub fn sweepClaiming(r: *Reads, part: Part, limit: u32) void {
        assert(limit <= sweep_mod.claim_max);
        r.share.claiming(part, limit);
    }

    pub fn sweepClaimed(r: *Reads, part: Part, limit: u32) void {
        assert(limit <= sweep_mod.claim_max);
        r.share.claimed(part, limit);
    }

    /// Takes a sweep's job as the real type does: refused only when every slot runs or
    /// waits, and else started at once, or kept until its character's running job ends.
    pub fn requestSweep(r: *Reads, part: Part, character_id: u32, user_id: u64, now: u64, wall: i64) error{ Busy, CharacterIdInvalid, UserIdInvalid }!void {
        assert(now > 0 and wall > 0);
        assert(user_id == World.userOf(character_id - id_base));
        if (r.used() == sweep_mod.claim_max) return error.Busy;
        r.waiting[r.waiting_len] = .{ .character_id = character_id, .part = part, .ready = 0 };
        r.waiting_len += 1;
        r.startWaiting();
        assert(r.used() <= sweep_mod.claim_max);
    }

    /// Slots running a read, and jobs waiting for one.
    fn used(r: *const Reads) u32 {
        var running: u32 = 0;
        for (r.pending) |slot| running += @intFromBool(slot != null);
        assert(r.waiting_len <= sweep_mod.claim_max);
        return running + r.waiting_len;
    }

    fn holds(r: *const Reads, character_id: u32) bool {
        assert(character_id >= id_base);
        assert(character_id < id_base + characters_max);
        for (r.pending) |slot| {
            if (slot) |held| if (held.character_id == character_id) return true;
        }
        return false;
    }

    /// Starts each waiting job whose character has no running one, the oldest first.
    fn startWaiting(r: *Reads) void {
        const count = r.waiting_len;
        assert(count <= sweep_mod.claim_max);
        // Compacted in place: the write index never passes the read index.
        r.waiting_len = 0;
        for (0..count) |read_at| {
            const next = r.waiting[read_at];
            assert(r.waiting_len <= read_at);
            var free: ?usize = null;
            for (r.pending, 0..) |slot, at| {
                if (slot == null and free == null) free = at;
            }
            if (free == null or r.holds(next.character_id)) {
                r.waiting[r.waiting_len] = next;
                r.waiting_len += 1;
                continue;
            }
            const ticks_max: u32 = if (r.world.calm) calm_read_ticks_max else read_ticks_max;
            r.pending[free.?] = .{ .character_id = next.character_id, .part = next.part, .ready = r.world.tick + 1 + r.world.draw(ticks_max) };
            if (next.part == .online) r.world.counts.online_started += 1;
        }
        assert(r.waiting_len <= count);
    }
};

const Workload = struct {
    world: World,
    store: IndustryStore,
    online_store: OnlineStore,
    reads: Reads,
    sweep: sweep_mod.Sweep(IndustryStore, Reads),
    online: sweep_mod.Sweep(OnlineStore, Reads),
};

fn dueFirst(w: *const World, judge: bool) ?u32 {
    var best: ?u32 = null;
    for (w.characters, 0..) |c, i| {
        const held = c.watch orelse continue;
        if (held.judge != judge or held.due_at > w.wall()) continue;
        if (best == null or held.due_at < w.characters[best.?].watch.?.due_at) best = @intCast(i);
    }
    assert(best == null or best.? < characters_max);
    return best;
}

/// Judges and claims as the statement does, all at once.
fn claim(w: *World, out: *[sweep_mod.claim_max]online.Claimed, limit: u8) sweep_mod.Claimed {
    var judged: u8 = 0;
    while (judged < watch.judge_max) : (judged += 1) {
        const index = dueFirst(w, true) orelse break;
        judgeOne(w, &w.characters[index], index);
    }
    var rows: u8 = 0;
    while (rows < limit) : (rows += 1) {
        const index = dueFirst(w, false) orelse break;
        const held = &w.characters[index].watch.?;
        held.judge = true;
        held.claimed_at = w.wall();
        held.due_at = w.wall() + wait_s;
        out[rows] = .{ .character_id = id_base + index, .user_id = World.userOf(index) };
    }
    w.counts.judged += judged;
    return .{ .rows = rows, .full = (limit > 0 and rows == limit) or judged == watch.judge_max };
}

fn finishOnline(wl: *Workload) void {
    const w = &wl.world;
    const out = wl.online_store.out orelse return;
    if (wl.online_store.ready > w.tick) return;
    wl.online_store.out = null;
    const limit = wl.online_store.limit;
    for (out[0..limit], 0..) |*row, at| {
        const index: u32 = @intCast((w.tick + at) % characters_max);
        row.* = .{ .character_id = id_base + index, .user_id = World.userOf(index) };
    }
    wl.online.onClaimed(.{ .rows = limit, .full = true }, w.now(), w.wall());
}

/// Tells the stored jobs done at the read and not yet told, as the statement does, checking
/// each against what ESI listed: not delivered before the read.
fn tell(w: *World, c: *Character, now: i64) void {
    const held = &c.watch.?;
    const read_at = c.read_at.?;
    assert(read_at <= now);
    var count: u32 = 0;
    for (c.stored) |job| {
        if (!job.done(read_at) or held.hasTold(job.id)) continue;
        if (held.judged) {
            for (c.real) |real| {
                if (real.id == job.id and real.delivered_at != null and real.delivered_at.? <= c.read_at.?) w.broken = true;
            }
            if (job.status == .paused) w.broken = true;
            w.counts.jobs_told += 1;
        } else w.counts.noted += 1;
        held.note(job.id);
        count += 1;
    }
    if (count == 0 or !held.judged) return;
    if (c.last_alert_at) |last| if (now - last < gap_s) {
        w.broken = true;
    };
    held.told_at = now;
    c.last_alert_at = now;
    c.alerts += 1;
    w.counts.alerts += 1;
}

fn judgeOne(w: *World, c: *Character, index: u32) void {
    const held = &c.watch.?;
    const now = w.wall();
    held.judge = false;
    if (c.refused) {
        w.counts.refused_judged += 1;
        held.due_at = now + day_s;
        return;
    }
    const fresh = if (c.read_at) |at| at >= held.claimed_at - cache_s else false;
    if (!fresh) {
        w.counts.stale += 1;
        held.due_at = now + most_s;
        return;
    }
    const open = if (held.told_at) |at| at <= now - gap_s else true;
    var waiting = false;
    var next: i64 = most_s;
    const read_at = c.read_at.?;
    for (c.stored) |job| {
        if (job.done(read_at) and !held.hasTold(job.id)) waiting = true;
        // A job that ended after the read is read again soon: the clamp makes it ESI's cache.
        if (job.listed() and job.status == .active and job.ends > read_at) next = @min(next, job.ends - now);
    }
    if (!held.judged or open) tell(w, c, now) else if (waiting) {
        w.counts.held += 1;
        next = @min(next, held.told_at.? + gap_s - now);
    }
    // A job gone from the list is forgotten.
    var kept: u32 = 0;
    for (held.told[0..held.told_len]) |id| {
        var listed = false;
        for (c.stored) |job| listed = listed or (job.listed() and job.id == id);
        if (!listed) continue;
        held.told[kept] = id;
        kept += 1;
    }
    held.told_len = kept;
    held.judged = true;
    held.due_at = now + std.math.clamp(next, cache_s, most_s);
    w.fold((@as(u64, index) << 8) | @as(u64, @intCast(@mod(held.due_at, 997))));
}

fn finishClaim(wl: *Workload) void {
    const w = &wl.world;
    const out = wl.store.out orelse return;
    if (wl.store.ready > w.tick) return;
    wl.store.out = null;
    w.counts.claims += 1;
    if (!w.calm and w.chance(8)) {
        w.counts.claim_failures += 1;
        return wl.sweep.onClaimed(error.StoreFailed, w.now(), w.wall());
    }
    const claimed = claim(w, out, wl.store.limit);
    w.counts.claimed += claimed.rows;
    wl.sweep.onClaimed(claimed, w.now(), w.wall());
}

/// Ends each read that is ready: what ESI lists is stored, unless ESI fails or refuses it,
/// or the token or the tick is gone.
fn finishReads(wl: *Workload) void {
    const w = &wl.world;
    for (&wl.reads.pending) |*slot| {
        const held = slot.* orelse continue;
        if (held.ready > w.tick) continue;
        slot.* = null;
        if (held.part == .online) continue;
        assert(held.part == .industry_jobs);
        const index = held.character_id - id_base;
        const c = &w.characters[index];
        if (!w.calm and w.chance(15)) {
            w.counts.reads_failed += 1;
            continue;
        }
        if (!w.calm and w.chance(5)) {
            w.counts.reads_refused += 1;
            if (c.token and w.ticked[World.userOf(index) - 1]) c.refused = true;
            continue;
        }
        // A refused part is not due until a new grant: the job asks for nothing.
        if (!c.token or !w.ticked[World.userOf(index) - 1] or c.refused) {
            w.counts.reads_dropped += 1;
            continue;
        }
        for (c.real, &c.stored) |real, *stored| stored.* = if (real.listed()) real else .{};
        c.read_at = w.wall();
        c.refused = false;
        w.counts.reads_stored += 1;
    }
    // A job that waited for its character's running one starts once that one ends.
    wl.reads.startWaiting();
}

/// A job started in a free slot, ended, paused or resumed, made ready, or delivered.
fn changeJob(w: *World) void {
    const c = &w.characters[w.draw(characters_max)];
    const job = &c.real[w.draw(slots_max)];
    const now = w.wall();
    if (!job.listed()) {
        w.next_id += 1;
        job.* = .{ .id = w.next_id, .ends = now + @as(i64, 1 + w.draw(180)) * 60 };
        w.counts.started += 1;
        return;
    }
    switch (w.draw(4)) {
        0 => job.ends = now - @as(i64, w.draw(30)) * 60,
        1 => {
            job.status = if (job.status == .paused) .active else .paused;
            w.counts.paused += @intFromBool(job.status == .paused);
        },
        2 => job.status = if (job.ends <= now and job.status == .active) .ready else job.status,
        else => {
            // Done and not yet told by its watch: the next read must find it gone.
            if (job.done(now)) if (c.watch) |held| if (held.judged and !held.hasTold(job.id)) {
                w.counts.delivered_before_judging += 1;
            };
            job.delivered_at = now;
            w.counts.delivered += 1;
        },
    }
}

fn storm(wl: *Workload) void {
    const w = &wl.world;
    if (w.chance(3)) {
        const user = w.draw(users_max);
        switch (w.draw(2)) {
            0 => w.chose[user] = !w.chose[user],
            else => w.ticked[user] = !w.ticked[user],
        }
        w.counts.changes += 1;
    }
    if (w.chance(2)) {
        const c = &w.characters[w.draw(characters_max)];
        c.token = !c.token;
        w.counts.changes += 1;
    }
    if (w.chance(40)) changeJob(w);
    w.sync();
    if (w.chance(1)) restart(wl);
}

/// The calm's start: every choice and tick on, every refusal cleared, no job paused, and a few characters' jobs
/// that end within hours, two of each 15 minutes apart, so the calm sees each run, then
/// end, the second within the gap after the first one's alert.
fn endSoon(w: *World) void {
    assert(w.calm);
    w.chose = @splat(true);
    w.ticked = @splat(true);
    for (&w.characters) |*c| {
        // Every pilot grants again, which clears EVE's refusals and wakes the watch.
        if (c.refused) if (c.watch) |*held| {
            if (!held.judge) held.due_at = @min(held.due_at, w.wall());
        };
        c.refused = false;
        for (&c.real) |*job| {
            if (job.status == .paused) job.status = .active;
        }
    }
    w.sync();
    var count: u32 = 0;
    while (count < 3) : (count += 1) {
        const c = &w.characters[w.draw(characters_max)];
        const ends = w.wall() + @as(i64, 1 + w.draw(8)) * hour_s;
        for (c.real[0..2], 0..) |*job, at| {
            w.next_id += 1;
            job.* = .{ .id = w.next_id, .ends = ends + @as(i64, @intCast(at)) * 15 * 60 };
        }
    }
    assert(count == 3);
}

fn restart(wl: *Workload) void {
    const w = &wl.world;
    if (wl.store.out) |out| {
        if (w.chance(50)) {
            _ = claim(w, out, wl.store.limit);
            w.counts.restarts_committed += 1;
        }
    }
    initSweeps(wl);
    w.counts.restarts += 1;
}

/// Names a broken rule, so a failing seed says which.
fn broke(comptime why: []const u8) Error {
    comptime assert(why.len > 0);
    std.debug.print("sim industry_alerts: {s}\n", .{why});
    return error.InvariantBroken;
}

/// Every job done a while ago and still listed is told, or noted by a first judgment.
fn checkCalm(wl: *Workload) Error!void {
    const w = &wl.world;
    // A done job waits at most the longest gap to be read, a wait to be judged, and the
    // gap between two alerts, with a read and a wait after it.
    const lag_s: i64 = most_s + gap_s + 3 * wait_s + cache_s;
    comptime assert(lag_s < 2 * hour_s);
    for (w.characters) |c| {
        const held = c.watch orelse continue;
        for (c.real) |job| {
            if (!job.done(w.wall() - lag_s)) continue;
            if (!held.hasTold(job.id)) return broke("a job done a while ago was never told");
        }
    }
    w.counts.calms_checked += 1;
}

fn runOnce(seed: u64, wl: *Workload) Error!Counts {
    wl.world = .{
        .random = .init(seed ^ 0x1d05),
        .tick = 0,
        .calm = false,
        .broken = false,
        .next_id = 0,
        .characters = @splat(.{}),
        .chose = @splat(true),
        .ticked = @splat(true),
        .counts = .{},
    };
    const w = &wl.world;
    for (&w.characters, 0..) |*c, i| {
        w.next_id += 1;
        c.real[0] = .{ .id = w.next_id, .ends = w.wall() + @as(i64, @intCast(i)) * 20 * 60 };
    }
    w.sync();
    initSweeps(wl);
    var cycle: u32 = 0;
    while (cycle < cycles) : (cycle += 1) {
        w.calm = false;
        var step: u32 = 0;
        while (step < storm_ticks + calm_ticks) : (step += 1) {
            if (step == storm_ticks) {
                w.calm = true;
                endSoon(w);
            }
            w.tick += 1;
            if (!w.calm) storm(wl);
            finishReads(wl);
            finishClaim(wl);
            finishOnline(wl);
            wl.online.tick(w.now());
            wl.sweep.tick(w.now());
            try checkTick(wl);
        }
        try checkCalm(wl);
    }
    return w.counts;
}

fn initSweeps(wl: *Workload) void {
    const w = &wl.world;
    wl.store = .{ .world = w };
    wl.online_store = .{ .world = w };
    wl.reads = .{ .world = w };
    wl.sweep.init(&wl.store, &wl.reads, w.now());
    wl.online.init(&wl.online_store, &wl.reads, w.now());
    assert(!wl.sweep.claiming and !wl.online.claiming);
}

fn checkTick(wl: *const Workload) Error!void {
    const w = &wl.world;
    if (w.broken) return broke("a job was told that ESI said otherwise of, paused, or within the gap");
    const counts = wl.sweep.counts;
    if (counts.started + counts.skipped != counts.claimed) return broke("a claimed character neither started nor skipped");
    for (w.characters) |c| {
        if (c.watch == null and c.alerts != 0) return broke("an alert for a character with no watch");
        const held = c.watch orelse continue;
        for (held.told[0..held.told_len], 0..) |id, at| {
            for (held.told[0..at]) |earlier| if (earlier == id) return broke("a job told twice");
        }
    }
}

pub fn run(seed: u64) Error!Counts {
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return broke("two runs of one seed differ");
    assert(counts.trace != fnv_offset);
    return counts;
}
