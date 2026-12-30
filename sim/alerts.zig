//! Alerts sweep workload for the simulation run.
//!
//! The real sweep (src/esi/online_sweep.zig, with src/alerts/watch.zig's spec) runs over a
//! model of Postgres that applies the claim's rules after a drawn delay: a watch for each
//! character whose person chose skill queue alerts, ticked My characters and holds a token
//! (added and deleted as the triggers do, its alerts with it); due watches at step judge
//! judged from the stored queue, all in the one statement; due watches at step read moved
//! to step judge ten minutes on. A model of the read jobs starts each claimed character's
//! background read, which stores what ESI holds then, or fails (ESI down), or is refused;
//! a read stores nothing once the character's token or tick is gone. A job for a character
//! whose read runs waits for it, as the real read jobs keep it. Beside it the real
//! sweep of last times in game runs with a backlog that never ends, sharing the same four
//! slots through the real `SweepShare`, so the alerts sweep must still get its turns.
//!
//! The run alternates storms and calms. In a storm pilots turn the choice, the tick and the
//! token on and off, also while a read runs; queues are made longer or shorter, paused and
//! started again, also between a read and its judgment; ESI fails reads and refuses some;
//! Postgres fails claims; and the process restarts now and then, at any step (a claim out
//! may or may not have been committed, and reads in flight are lost). A calm has none of
//! these and lasts longer than a day, so every watch is read and judged again.
//!
//! Checked as the run goes:
//!   - an alert is told only for a character watched at that moment, and every alert of a
//!     watch goes with it;
//!   - a queue that stops while it is watched, after a judgment found it running, is told
//!     stopped at most once until a judgment finds it running again, and in a calm exactly
//!     once by the calm's end;
//!   - by a calm's end every watch's state is its queue's real state;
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
const State = watch.State;
const Part = cc.esi.character_parts.Part;
const reads_mod = cc.esi.character_reads;

const characters_max: u32 = 12;
const users_max: u32 = 3;
const id_base: u32 = 90_000_000;
/// Seconds of wall time a tick: the sweep's interval.
const tick_s: i64 = 60;
const tick_ns: u64 = sweep_mod.interval_ns;
const storm_ticks: u32 = 600;
/// Longer than a day and the ten minutes a judgment waits, with room for the sweep.
const calm_ticks: u32 = 1_700;
const cycles: u32 = 6;
const store_ticks_max: u32 = 3;
const read_ticks_max: u32 = 20;
const calm_read_ticks_max: u32 = 5;
const day_s: i64 = 86_400;
const hour_s: i64 = 3_600;
const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

comptime {
    assert(tick_ns == @as(u64, @intCast(tick_s)) * std.time.ns_per_s);
    assert(@as(i64, calm_ticks) * tick_s > day_s + 2 * hour_s);
    assert(@as(i64, calm_read_ticks_max + 1) * tick_s < cc.constants.alerts_judge_wait_s);
    assert(characters_max % users_max == 0);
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
    reads_dropped: u64 = 0,
    told_ending: u64 = 0,
    told_stopped: u64 = 0,
    forgotten: u64 = 0,
    changes: u64 = 0,
    queue_changes: u64 = 0,
    restarts: u64 = 0,
    restarts_committed: u64 = 0,
    online_started: u64 = 0,
    calms_checked: u64 = 0,
    trace: u64 = fnv_offset,
};

const Queue = struct {
    /// Unix seconds the queue ends; null when empty.
    ends: ?i64 = null,
    paused: bool = false,

    fn state(queue: Queue, now: i64) State {
        assert(now > 0);
        const ends = queue.ends orelse return .stopped;
        if (queue.paused or ends <= now) return .stopped;
        return if (ends <= now + day_s) .ending else .fine;
    }
};

const Watch = struct {
    state: ?State = null,
    judge: bool = false,
    due_at: i64 = 0,
};

const Character = struct {
    token: bool = true,
    /// What ESI holds, and what Postgres stored with when.
    real: Queue = .{},
    stored: Queue = .{},
    read_at: ?i64 = null,
    watch: ?Watch = null,
    /// Stopped alerts held for this watch, and whether one is owed: a judgment found the
    /// queue running, and it stopped since.
    alerts: u32 = 0,
    stopped_told: u32 = 0,
    running_judged: bool = false,
};

const Pending = struct { character_id: u32, part: Part, ready: u32 };

const World = struct {
    random: std.Random.DefaultPrng,
    tick: u32,
    calm: bool,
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

    /// Adds and deletes watches as the triggers do; a watch's alerts go with it.
    fn sync(w: *World) void {
        for (&w.characters, 0..) |*c, i| {
            const user = userOf(@intCast(i)) - 1;
            const wanted = w.chose[user] and w.ticked[user] and c.token;
            if (wanted and c.watch == null) c.watch = .{ .due_at = w.wall() };
            if (!wanted and c.watch != null) {
                w.counts.forgotten += c.alerts;
                c.* = .{ .token = c.token, .real = c.real, .stored = c.stored, .read_at = c.read_at };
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

const AlertsStore = Store(sweep_mod.alerts_spec);
const OnlineStore = Store(sweep_mod.online_spec);

/// Plays the read jobs' four sweep slots, shared by both sweeps through the real
/// `SweepShare`: a skill queue read stores what ESI holds; a last-time-in-game read only
/// takes its slot for a while.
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
            // In a calm a read ends well inside the ten minutes its judgment waits.
            const ticks_max: u32 = if (r.world.calm) calm_read_ticks_max else read_ticks_max;
            r.pending[free.?] = .{ .character_id = next.character_id, .part = next.part, .ready = r.world.tick + 1 + r.world.draw(ticks_max) };
            if (next.part == .online) r.world.counts.online_started += 1;
        }
        assert(r.waiting_len <= count);
    }
};

const Workload = struct {
    world: World,
    store: AlertsStore,
    online_store: OnlineStore,
    reads: Reads,
    sweep: sweep_mod.Sweep(AlertsStore, Reads),
    /// The last-time-in-game sweep, with a backlog that never ends: every claim is full.
    online: sweep_mod.Sweep(OnlineStore, Reads),
};

/// The due watch at `step` due longest, by due time then character, as the index orders.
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
        held.due_at = w.wall() + @as(i64, cc.constants.alerts_judge_wait_s);
        out[rows] = .{ .character_id = id_base + index, .user_id = World.userOf(index) };
    }
    w.counts.judged += judged;
    return .{ .rows = rows, .full = (limit > 0 and rows == limit) or judged == watch.judge_max };
}

/// Ends the online claim when it is ready: always full, of characters taken in turn.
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

fn judgeOne(w: *World, c: *Character, index: u32) void {
    const held = &c.watch.?;
    const now = w.wall();
    held.judge = false;
    const fresh = if (c.read_at) |at| at >= now - hour_s else false;
    if (!fresh) {
        w.counts.stale += 1;
        held.due_at = now + 3 * hour_s;
        return;
    }
    const state = c.stored.state(now);
    const was = held.state;
    const ending_told = state == .ending and (was == null or was.? == .fine);
    const stopped_told = state == .stopped and was != null and was.? != .stopped;
    if (ending_told) w.counts.told_ending += 1;
    if (ending_told or stopped_told) c.alerts += 1;
    if (stopped_told) {
        w.counts.told_stopped += 1;
        c.stopped_told += 1;
    }
    if (state != .stopped) {
        c.running_judged = true;
        c.stopped_told = 0;
    }
    held.state = state;
    const next: i64 = switch (state) {
        .fine => c.stored.ends.? - day_s - now,
        .ending => c.stored.ends.? - now,
        .stopped => day_s,
    };
    held.due_at = now + std.math.clamp(next, hour_s, day_s);
    w.fold((@as(u64, index) << 8) | @backingInt(state));
}

/// Ends the claim when it is ready: its rows, or a failure in a storm.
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

/// Ends each read that is ready: what ESI holds is stored, unless ESI fails or refuses it,
/// or the token or the tick is gone.
fn finishReads(wl: *Workload) void {
    const w = &wl.world;
    for (&wl.reads.pending) |*slot| {
        const held = slot.* orelse continue;
        if (held.ready > w.tick) continue;
        slot.* = null;
        if (held.part == .online) continue;
        const index = held.character_id - id_base;
        const c = &w.characters[index];
        if (!w.calm and w.chance(15)) {
            w.counts.reads_failed += 1;
            continue;
        }
        if (!w.calm and w.chance(5)) {
            w.counts.reads_refused += 1;
            continue;
        }
        if (!c.token or !w.ticked[World.userOf(index) - 1]) {
            w.counts.reads_dropped += 1;
            continue;
        }
        c.stored = c.real;
        c.read_at = w.wall();
        w.counts.reads_stored += 1;
    }
    // A job that waited for its character's running one starts once that one ends.
    wl.reads.startWaiting();
}

/// A storm's pilot changes and queue changes.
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
    if (w.chance(10)) {
        const c = &w.characters[w.draw(characters_max)];
        const now = w.wall();
        switch (w.draw(4)) {
            0 => c.real = .{ .ends = now + @as(i64, w.draw(3 * 24)) * hour_s },
            1 => c.real = .{},
            2 => c.real.paused = c.real.ends != null,
            else => c.real = .{ .ends = now + @as(i64, w.draw(90)) * 60 },
        }
        w.counts.queue_changes += 1;
    }
    w.sync();
    if (w.chance(1)) restart(wl);
}

/// The storm's last change: every person's choice and tick on, and a few queues that end
/// within hours, their watches due now, so the calm sees each run, then stop.
fn stopSoon(w: *World) void {
    assert(w.calm);
    // Everyone turns alerts on and ticks My characters as the calm starts, so it has
    // watches to check; tokens stay as the storm left them.
    w.chose = @splat(true);
    w.ticked = @splat(true);
    w.sync();
    var count: u32 = 0;
    while (count < 3) : (count += 1) {
        const c = &w.characters[w.draw(characters_max)];
        c.real = .{ .ends = w.wall() + @as(i64, 2 + w.draw(6)) * hour_s };
        const held = &(c.watch orelse continue);
        if (!held.judge) held.due_at = w.wall();
    }
    assert(count == 3);
    w.counts.queue_changes += count;
}

/// The process restarts: a claim out may have been committed, and reads in flight are lost.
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

/// Every watch's state is its queue's real one, as of now or of `lag_s` ago (a change
/// that just happened waits for its judgment), and every stop seen running is told once.
fn checkCalm(w: *World) Error!void {
    const lag_s: i64 = 1_800;
    assert(lag_s > @as(i64, cc.constants.alerts_judge_wait_s));
    for (w.characters) |c| {
        const held = c.watch orelse continue;
        const state = held.state orelse return error.InvariantBroken;
        if (state != c.real.state(w.wall()) and state != c.real.state(w.wall() - lag_s)) return error.InvariantBroken;
        if (state == .stopped and c.running_judged and c.stopped_told != 1) return error.InvariantBroken;
    }
    w.counts.calms_checked += 1;
}

fn runOnce(seed: u64, wl: *Workload) Error!Counts {
    wl.world = .{
        .random = .init(seed ^ 0xa1e7),
        .tick = 0,
        .calm = false,
        .characters = @splat(.{}),
        .chose = @splat(true),
        .ticked = @splat(true),
        .counts = .{},
    };
    const w = &wl.world;
    for (&w.characters, 0..) |*c, i| c.real = .{ .ends = w.wall() + @as(i64, @intCast(i)) * 4 * hour_s };
    w.sync();
    initSweeps(wl);
    var cycle: u32 = 0;
    while (cycle < cycles) : (cycle += 1) {
        w.calm = false;
        var step: u32 = 0;
        while (step < storm_ticks + calm_ticks) : (step += 1) {
            if (step == storm_ticks) {
                w.calm = true;
                stopSoon(w);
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
        try checkCalm(w);
    }
    return w.counts;
}

/// Both sweeps and the read jobs start over, as at the process's start.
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
    const counts = wl.sweep.counts;
    if (counts.started + counts.skipped != counts.claimed) return error.InvariantBroken;
    for (w.characters) |c| {
        if (c.watch == null and (c.alerts != 0 or c.stopped_told != 0)) return error.InvariantBroken;
        if (c.stopped_told > 1) return error.InvariantBroken;
    }
}

pub fn run(seed: u64) Error!Counts {
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    return counts;
}
