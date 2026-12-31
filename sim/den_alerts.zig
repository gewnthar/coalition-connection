//! Mercenary den alerts' workload for the simulation run.
//!
//! The real sweep (src/esi/online_sweep.zig, with src/alerts/dens_watch.zig's spec) runs
//! over a model of Postgres that applies the claim's rules after a drawn delay: a watch for
//! each character whose person chose den alerts, ticked Mercenary dens and holds a token
//! (added and deleted as the triggers do, its notes with it); due watches at step judge
//! judged from the stored dens and operations, all in the one statement; due watches at
//! step read moved to step judge ten minutes on. A model of the read jobs starts each
//! claimed character's background read, which ends whole, storing what ESI lists then; or
//! stores the dens' list and then fails at the operations, so the read isn't whole; or
//! fails first (ESI down); or is refused. A read stores nothing once the character's token
//! or tick is gone. Beside it the real sweep of last times in game runs with a backlog that
//! never ends, sharing the same four slots through the real `SweepShare`.
//!
//! The run alternates storms and calms. In a storm pilots turn the choice, the tick and the
//! token on and off, also while a read runs; dens are reinforced, their reinforcements end,
//! they are disabled and run again, vanish and come back, and operations come and go, also
//! between a read and its judgment; ESI fails reads and refuses some; Postgres fails
//! claims; and the process restarts now and then, at any step. A calm has none of these.
//!
//! Checked as the run goes:
//!   - nobody is told what ESI didn't say: a den told reinforced was, with that end, at a
//!     whole read made since its watch was claimed; one told disabled was disabled then;
//!     one told gone was missing from a whole, successful list; an operation told was
//!     available; a refused or stale read is never judged;
//!   - nothing is told twice while its character is watched;
//!   - by a calm's end every reinforcement still running, every den disabled and every
//!     operation available a while ago is told, or was noted by its watch's first
//!     judgment, and no den gone a while ago is still known;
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
const dens_watch = cc.alerts.dens_watch;
const Part = cc.esi.character_parts.Part;
const reads_mod = cc.esi.character_reads;

const characters_max: u32 = 12;
const users_max: u32 = 3;
/// Den and operation slots a character's model has; a slot's thing is replaced by a new
/// one now and then.
const slots_max: u32 = 3;
/// Things one watch tells while watched, at most, kept to check none is told twice.
const told_max: u32 = 64;
const id_base: u32 = 90_000_000;
const tick_s: i64 = 60;
const tick_ns: u64 = sweep_mod.interval_ns;
const storm_ticks: u32 = 600;
const calm_ticks: u32 = 400;
const cycles: u32 = 6;
const store_ticks_max: u32 = 3;
const read_ticks_max: u32 = 20;
const calm_read_ticks_max: u32 = 5;
const day_s: i64 = 86_400;
const hour_s: i64 = 3_600;
const wait_s: i64 = cc.constants.alerts_judge_wait_s;
const cache_s: i64 = dens_watch.cache_s;
const next_s: i64 = dens_watch.next_s;
const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

comptime {
    assert(tick_ns == @as(u64, @intCast(tick_s)) * std.time.ns_per_s);
    assert(@as(i64, calm_read_ticks_max + 1) * tick_s < wait_s);
    assert(characters_max % users_max == 0);
    assert(next_s > 0 and cache_s < wait_s);
}

pub const Error = error{InvariantBroken};

pub const Counts = struct {
    claims: u64 = 0,
    claim_failures: u64 = 0,
    claimed: u64 = 0,
    judged: u64 = 0,
    stale: u64 = 0,
    reads_whole: u64 = 0,
    reads_half: u64 = 0,
    reads_failed: u64 = 0,
    reads_refused: u64 = 0,
    reads_dropped: u64 = 0,
    refused_judged: u64 = 0,
    noted: u64 = 0,
    reinforced: u64 = 0,
    disabled: u64 = 0,
    gone: u64 = 0,
    operations: u64 = 0,
    changes: u64 = 0,
    restarts: u64 = 0,
    restarts_committed: u64 = 0,
    online_started: u64 = 0,
    calms_checked: u64 = 0,
    trace: u64 = fnv_offset,
};

/// A den as ESI shows it: ID (0 for none), whether it is disabled, and the end of its
/// reinforcement, if any.
const Den = struct {
    id: u32 = 0,
    disabled: bool = false,
    reinforced_until: ?i64 = null,
    /// Since when it was this way, so a calm can tell what is old enough to be told.
    since: i64 = 0,
};

/// An operation as ESI shows it: ID (0 for none) and whether it is available.
const Operation = struct {
    id: u32 = 0,
    available: bool = false,
    since: i64 = 0,
};

/// What a watch knows of a den, as `den_alert_dens` holds it.
const Known = struct { id: u32 = 0, reinforced_until: ?i64 = null, disabled: bool = false };

/// What a watch told, to check none is told twice: a kind, the thing, and a reinforcement's
/// end.
const Told = struct { event: u8, id: u32, until: i64 };

const Watch = struct {
    judge: bool = false,
    due_at: i64 = 0,
    claimed_at: i64 = 0,
    judged: bool = false,
    known: [slots_max * 2]Known = @splat(.{}),
    offered: [slots_max * 2]u32 = @splat(0),
    /// The latest things told, `told_max` at most, the oldest written over.
    told: [told_max]Told = undefined,
    told_count: u64 = 0,
};

const Character = struct {
    token: bool = true,
    real: [slots_max]Den = @splat(.{}),
    real_operations: [slots_max]Operation = @splat(.{}),
    /// What the tables hold: the dens as the last whole list gave them, and the rest as the
    /// last whole read did.
    stored: [slots_max]Den = @splat(.{}),
    stored_operations: [slots_max]Operation = @splat(.{}),
    /// When the last whole list was read, and the last whole read.
    listed_at: ?i64 = null,
    read_at: ?i64 = null,
    /// What ESI listed at the last whole list and the last whole read, to check alerts by.
    seen: [slots_max]Den = @splat(.{}),
    seen_operations: [slots_max]Operation = @splat(.{}),
    refused: bool = false,
    watch: ?Watch = null,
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

    /// Adds and deletes watches as the triggers do; a watch's notes go with it, and with
    /// the tick or the token what was read.
    fn sync(w: *World) void {
        for (&w.characters, 0..) |*c, i| {
            const user = userOf(@intCast(i)) - 1;
            const wanted = w.chose[user] and w.ticked[user] and c.token;
            if (wanted and c.watch == null) c.watch = .{ .due_at = w.wall() };
            if (!wanted and c.watch != null) c.watch = null;
            if (!w.ticked[user] or !c.token) {
                c.stored = @splat(.{});
                c.stored_operations = @splat(.{});
                c.listed_at = null;
                c.read_at = null;
                c.refused = false;
            }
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

const DenStore = Store(sweep_mod.dens_spec);
const OnlineStore = Store(sweep_mod.online_spec);

/// Plays the read jobs' four sweep slots, shared by both sweeps through the real
/// `SweepShare`.
const Reads = struct {
    world: *World,
    share: reads_mod.SweepShare = .{},
    pending: [sweep_mod.claim_max]?Pending = @splat(null),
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

    pub fn requestSweep(r: *Reads, part: Part, character_id: u32, user_id: u64, now: u64, wall: i64) error{ Busy, CharacterIdInvalid, UserIdInvalid }!void {
        assert(now > 0 and wall > 0);
        assert(user_id == World.userOf(character_id - id_base));
        if (r.used() == sweep_mod.claim_max) return error.Busy;
        r.waiting[r.waiting_len] = .{ .character_id = character_id, .part = part, .ready = 0 };
        r.waiting_len += 1;
        r.startWaiting();
        assert(r.used() <= sweep_mod.claim_max);
    }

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
    store: DenStore,
    online_store: OnlineStore,
    reads: Reads,
    sweep: sweep_mod.Sweep(DenStore, Reads),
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

/// Tells one thing, checking it was never told while watched.
fn tellOne(w: *World, held: *Watch, told: Told) void {
    assert(held.judged);
    assert(told.id != 0);
    const filled: usize = @intCast(@min(held.told_count, told_max));
    for (held.told[0..filled]) |earlier| {
        if (std.meta.eql(earlier, told)) w.broken = true;
    }
    held.told[@intCast(held.told_count % told_max)] = told;
    held.told_count += 1;
    switch (told.event) {
        16 => w.counts.reinforced += 1,
        17 => w.counts.disabled += 1,
        18 => w.counts.gone += 1,
        else => w.counts.operations += 1,
    }
    w.fold((@as(u64, told.event) << 32) | told.id);
}

fn knownOf(held: *Watch, id: u32) ?*Known {
    assert(id != 0);
    assert(held.known.len == slots_max * 2);
    for (&held.known) |*known| if (known.id == id) return known;
    return null;
}

/// The dens' events, checked against what ESI said at the whole list and read, and noted.
fn judgeDens(w: *World, c: *Character, held: *Watch, now: i64) void {
    for (c.stored, c.seen) |den, seen| {
        if (den.id == 0) continue;
        // What is stored is what ESI listed at the last whole read.
        if (seen.id != den.id or seen.disabled != den.disabled) w.broken = true;
        const known = knownOf(held, den.id);
        const reinforced = if (den.reinforced_until) |end| end > now else false;
        if (reinforced and (known == null or known.?.reinforced_until != den.reinforced_until)) {
            if (held.judged) tellOne(w, held, .{ .event = 16, .id = den.id, .until = den.reinforced_until.? }) else w.counts.noted += 1;
        }
        if (den.disabled and (known == null or !known.?.disabled)) {
            if (held.judged) tellOne(w, held, .{ .event = 17, .id = den.id, .until = c.read_at.? }) else w.counts.noted += 1;
        }
    }
    // Gone: known, and no longer in the dens' table, which only a whole list changes.
    for (&held.known) |*known| {
        if (known.id == 0) continue;
        var listed = false;
        for (c.stored) |den| listed = listed or den.id == known.id;
        if (listed) continue;
        for (c.seen) |seen| if (seen.id == known.id) {
            w.broken = true;
        };
        if (held.judged) tellOne(w, held, .{ .event = 18, .id = known.id, .until = 0 });
        known.* = .{};
    }
    // Noted: every den stored, the reinforcement seen kept when none is.
    for (c.stored) |den| {
        if (den.id == 0) continue;
        const reinforced = if (den.reinforced_until) |end| (if (end > now) end else null) else null;
        if (knownOf(held, den.id)) |known| {
            if (reinforced) |end| known.reinforced_until = end;
            known.disabled = den.disabled;
            continue;
        }
        const free = for (&held.known) |*slot| {
            if (slot.id == 0) break slot;
        } else unreachable;
        free.* = .{ .id = den.id, .reinforced_until = reinforced, .disabled = den.disabled };
    }
}

/// The operations' events: each available one not offered before, then the notes.
fn judgeOperations(w: *World, c: *Character, held: *Watch) void {
    for (c.stored_operations, c.seen_operations) |operation, seen| {
        if (operation.id == 0 or !operation.available) continue;
        if (seen.id != operation.id or !seen.available) w.broken = true;
        var offered = false;
        for (held.offered) |id| offered = offered or id == operation.id;
        if (offered) continue;
        if (held.judged) tellOne(w, held, .{ .event = 19, .id = operation.id, .until = 0 }) else w.counts.noted += 1;
        for (&held.offered) |*slot| if (slot.* == 0) {
            slot.* = operation.id;
            break;
        };
    }
    // An operation no longer listed is forgotten.
    for (&held.offered) |*slot| {
        if (slot.* == 0) continue;
        var listed = false;
        for (c.stored_operations) |operation| listed = listed or operation.id == slot.*;
        if (!listed) slot.* = 0;
    }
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
    held.due_at = now + next_s;
    if (!fresh) {
        w.counts.stale += 1;
        return;
    }
    judgeDens(w, c, held, now);
    judgeOperations(w, c, held);
    held.judged = true;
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

/// Ends each read that is ready: whole, half (the list stored, then the operations failed),
/// failed, refused, or dropped once the token or the tick is gone.
fn finishReads(wl: *Workload) void {
    const w = &wl.world;
    for (&wl.reads.pending) |*slot| {
        const held = slot.* orelse continue;
        if (held.ready > w.tick) continue;
        slot.* = null;
        if (held.part == .online) continue;
        assert(held.part == .dens);
        const index = held.character_id - id_base;
        const c = &w.characters[index];
        const ticked = w.ticked[World.userOf(index) - 1];
        if (!w.calm and w.chance(10)) {
            w.counts.reads_failed += 1;
            continue;
        }
        if (!w.calm and w.chance(4)) {
            w.counts.reads_refused += 1;
            if (c.token and ticked) c.refused = true;
            continue;
        }
        // A refused part is not due until a new grant: the job asks for nothing.
        if (!c.token or !ticked or c.refused) {
            w.counts.reads_dropped += 1;
            continue;
        }
        // The list is stored whole: a den gone from it goes from the table.
        for (c.real, &c.stored, &c.seen) |real, *stored, *seen| {
            if (real.id != 0 and stored.id == real.id) {
                seen.* = stored.*;
                continue;
            }
            stored.* = if (real.id == 0) .{} else .{ .id = real.id };
            seen.* = stored.*;
        }
        c.listed_at = w.wall();
        if (!w.calm and w.chance(10)) {
            w.counts.reads_half += 1;
            continue;
        }
        c.stored = c.real;
        c.seen = c.real;
        c.stored_operations = c.real_operations;
        c.seen_operations = c.real_operations;
        c.read_at = w.wall();
        c.refused = false;
        w.counts.reads_whole += 1;
    }
    wl.reads.startWaiting();
}

/// A den reinforced or its reinforcement ended, disabled or run again, vanished or new;
/// an operation offered, taken or gone.
fn change(w: *World) void {
    const c = &w.characters[w.draw(characters_max)];
    const now = w.wall();
    const at = w.draw(slots_max);
    if (w.chance(50)) {
        const den = &c.real[at];
        den.since = now;
        if (den.id == 0) {
            w.next_id += 1;
            den.* = .{ .id = w.next_id, .since = now };
            return;
        }
        switch (w.draw(4)) {
            0 => den.reinforced_until = if (den.reinforced_until == null) now + @as(i64, 1 + w.draw(48)) * hour_s else null,
            1 => den.disabled = !den.disabled,
            2 => den.reinforced_until = if (den.reinforced_until) |_| now - 60 else null,
            else => den.* = .{},
        }
        return;
    }
    const operation = &c.real_operations[at];
    if (operation.id == 0) {
        w.next_id += 1;
        operation.* = .{ .id = w.next_id, .available = w.chance(70), .since = now };
    } else if (w.chance(50)) operation.available = !operation.available else operation.* = .{};
    operation.since = now;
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
    if (w.chance(40)) change(w);
    w.sync();
    if (w.chance(1)) restart(wl);
}

/// The calm's start: every choice and tick on, every refusal cleared.
fn settle(w: *World) void {
    assert(w.calm);
    w.chose = @splat(true);
    w.ticked = @splat(true);
    for (&w.characters) |*c| {
        c.token = true;
        // Every pilot grants again: that clears EVE's refusal and wakes the watch, unless
        // it waits for its judge.
        if (c.refused) if (c.watch) |*held| {
            if (!held.judge) held.due_at = @min(held.due_at, w.wall());
        };
        c.refused = false;
    }
    w.sync();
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

fn broke(comptime why: []const u8) Error {
    comptime assert(why.len > 0);
    std.debug.print("sim den_alerts: {s}\n", .{why});
    return error.InvariantBroken;
}

/// By a calm's end every watch knows what has held a while: each den reinforced or
/// disabled, each operation available, and no den gone.
fn checkCalm(wl: *Workload) Error!void {
    const w = &wl.world;
    // A change waits at most a round to be read, a wait to be judged, and a round more
    // when its read raced the claim.
    const lag_s: i64 = 2 * (next_s + wait_s) + cache_s + @as(i64, read_ticks_max) * tick_s;
    comptime assert(lag_s < @as(i64, calm_ticks) * tick_s);
    for (&w.characters) |*c| {
        const held = if (c.watch) |*held| held else continue;
        if (!held.judged) continue;
        for (c.real) |den| {
            if (den.id == 0 or den.since > w.wall() - lag_s) continue;
            const known = knownOf(held, den.id) orelse return broke("a den listed a while ago is unknown");
            if (den.disabled != known.disabled) return broke("a den disabled a while ago was never told");
            if (den.reinforced_until) |end| if (end > w.wall() and known.reinforced_until != end) return broke("a reinforcement a while ago was never told");
        }
        // Nothing changes in a calm, so a den known is one ESI still lists.
        for (held.known) |known| {
            if (known.id == 0) continue;
            var listed = false;
            for (c.real) |den| listed = listed or den.id == known.id;
            if (!listed) return broke("a den gone a while ago is still known");
        }
        for (c.real_operations) |operation| {
            if (operation.id == 0 or !operation.available or operation.since > w.wall() - lag_s) continue;
            var offered = false;
            for (held.offered) |id| offered = offered or id == operation.id;
            if (!offered) return broke("an operation available a while ago was never told");
        }
    }
    w.counts.calms_checked += 1;
}

fn runOnce(seed: u64, wl: *Workload) Error!Counts {
    wl.world = .{
        .random = .init(seed ^ 0xde25),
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
    for (&w.characters) |*c| {
        w.next_id += 1;
        c.real[0] = .{ .id = w.next_id };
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
                settle(w);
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
    if (w.broken) return broke("something was told twice, or told that ESI didn't say at a whole read");
    const counts = wl.sweep.counts;
    if (counts.started + counts.skipped != counts.claimed) return broke("a claimed character neither started nor skipped");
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
