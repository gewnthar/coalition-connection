//! Stockpile alerts' workload for the simulation run.
//!
//! The real sweep (src/esi/online_sweep.zig, with its stockpiles spec) runs over a model of
//! Postgres that applies src/alerts/stockpiles_watch.zig's claim after a drawn delay: a
//! watch for each character whose person chose stockpile alerts, ticked Inventory and
//! holds a token (added and deleted as the triggers do); the due watches, all in the one
//! statement, judge their persons' stockpiles that have alerts on and count a due
//! character. A stockpile is judged only when every character it counts has a whole read
//! shown that is newer than its last judgment, no later read of theirs was given up, and
//! EVE refused none of theirs. The sweep never asks for a read: beside it a model of the
//! inventory's own scheduled reads ends each read whole (showing what EVE holds then),
//! partial (some rows stored, the read given up), failed, or refused; a read stores nothing
//! once the character's token or tick is gone, and the tick or token going takes what was
//! read with it.
//!
//! The run alternates storms and calms. In a storm pilots turn the choice, the tick and the
//! token on and off, turn a stockpile's alerts on and off, change which characters count,
//! what is wanted and the lower level, take a thing off and put it back, and their hangars
//! fill and empty, also between a read and its judgment; reads fail, stop part way and are
//! refused; Postgres fails claims; and the process restarts now and then, with the claim
//! out committed or not. A calm has none of these.
//!
//! Checked as the run goes:
//!   - nobody is told of a shortage that a whole read didn't show: every character a told
//!     stockpile counts had its latest read whole, unrefused and newer than the last
//!     judgment, and what those reads showed is below the level;
//!   - no thing is told twice unless a judgment saw it full in between;
//!   - the things short at one judgment are one message for their stockpile;
//!   - the sweep never asks the read jobs for room or for a read;
//!   - by a calm's end every stockpile with alerts on was judged since the calm's middle,
//!     each thing below its level is told and none held in full is;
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
const stockpiles_watch = cc.alerts.stockpiles_watch;
const Part = cc.esi.character_parts.Part;
const spec = sweep_mod.stockpiles_spec;

const characters_max: u32 = 12;
const users_max: u32 = 3;
const per_user: u32 = characters_max / users_max;
/// Item types the hangars hold, and the stockpiles and things of each person.
const types_max: u32 = 4;
const piles_max: u32 = 2;
const things_max: u32 = 3;
const held_max: u32 = 40;
const wanted_max: u32 = 120;
const tick_s: i64 = 60;
const tick_ns: u64 = sweep_mod.interval_ns;
const gap_s: i64 = stockpiles_watch.gap_s;
const storm_ticks: u32 = 600;
const calm_ticks: u32 = 400;
const cycles: u32 = 6;
const store_ticks_max: u32 = 3;
const read_ticks_max: u32 = 20;
const calm_read_ticks_max: u32 = 5;
/// Ticks a character rests between its reads in a calm.
const calm_rest_ticks: u32 = 6;
const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

comptime {
    assert(tick_ns == @as(u64, @intCast(tick_s)) * std.time.ns_per_s);
    assert(characters_max % users_max == 0 and per_user <= 8);
    assert(things_max < types_max and piles_max * things_max <= 8);
    assert(!spec.reads and spec.judges);
    // A calm reads every character and judges every watch many times over by its middle.
    assert(@as(i64, 4) * (gap_s + @as(i64, calm_rest_ticks + calm_read_ticks_max + store_ticks_max) * tick_s) < @as(i64, calm_ticks / 2) * tick_s);
}

pub const Error = error{InvariantBroken};

pub const Counts = struct {
    claims: u64 = 0,
    claim_failures: u64 = 0,
    judged: u64 = 0,
    piles_judged: u64 = 0,
    piles_waiting: u64 = 0,
    alerts: u64 = 0,
    alerts_of_several: u64 = 0,
    things_told: u64 = 0,
    things_full_again: u64 = 0,
    reads_whole: u64 = 0,
    reads_partial: u64 = 0,
    reads_failed: u64 = 0,
    reads_refused: u64 = 0,
    reads_dropped: u64 = 0,
    changes: u64 = 0,
    edits: u64 = 0,
    restarts: u64 = 0,
    restarts_committed: u64 = 0,
    calms_checked: u64 = 0,
    trace: u64 = fnv_offset,
};

/// A thing of a stockpile: its type, what is wanted, the lower level, and whether it was
/// told (as `stockpile_things` holds it); `may_tell` is the check's own: no judgment saw
/// it full since it was last told.
const Thing = struct {
    type_index: u8 = 0,
    wanted: u32 = 1,
    low: ?u32 = null,
    told: bool = false,
    may_tell: bool = true,
};

const Pile = struct {
    alerts: bool = false,
    every: bool = true,
    /// The person's characters it counts when not `every`, one bit each.
    mask: u8 = 0,
    things: [things_max]Thing = @splat(.{}),
    judged_at: ?i64 = null,
};

const Outcome = enum { none, whole, partial, failed, refused };

const Character = struct {
    token: bool = true,
    /// What EVE holds now.
    real: [types_max]u32 = @splat(0),
    /// What the tables hold: the shown read, when it ended, and whether a later read was
    /// given up or EVE refused one.
    shown: [types_max]u32 = @splat(0),
    shown_at: ?i64 = null,
    failure: bool = false,
    refused: bool = false,
    /// The check's own: what EVE showed at the last whole read, and how the latest ended.
    seen: [types_max]u32 = @splat(0),
    last: Outcome = .none,
    whole_at: ?i64 = null,
    read_ready: ?u32 = null,
    read_ended: u32 = 0,
    watch_due: ?i64 = null,
};

const World = struct {
    random: std.Random.DefaultPrng,
    tick: u32,
    calm: bool,
    calm_started: i64,
    broken: bool,
    characters: [characters_max]Character,
    piles: [users_max][piles_max]Pile,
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

    /// Adds and deletes watches as the triggers do; with the tick or the token goes what
    /// was read.
    fn sync(w: *World) void {
        for (&w.characters, 0..) |*c, i| {
            const user = userOf(@intCast(i));
            const wanted = w.chose[user] and w.ticked[user] and c.token;
            if (wanted and c.watch_due == null) c.watch_due = w.wall();
            if (!wanted) c.watch_due = null;
            if (!w.ticked[user] or !c.token) {
                c.shown = @splat(0);
                c.shown_at = null;
                c.failure = false;
                c.refused = false;
                c.last = .none;
                c.whole_at = null;
            }
        }
    }
};

fn userOf(index: u32) u32 {
    assert(index < characters_max);
    const user = index % users_max;
    assert(user < users_max);
    return user;
}

fn counts(pile: *const Pile, user: u32, index: u32) bool {
    assert(user < users_max);
    assert(index < characters_max);
    if (userOf(index) != user) return false;
    return pile.every or ((pile.mask >> @intCast(index / users_max)) & 1) == 1;
}

/// Plays a claim's store: the same calls as src/esi/online_sweep.zig's `Store`.
const Store = struct {
    pub const sweep_spec = spec;
    out: ?*[sweep_mod.claim_max]online.Claimed = null,
    limit: u8 = 0,
    ready: u32 = 0,
    world: *World,

    pub fn submit(s: *Store, out: *[sweep_mod.claim_max]online.Claimed, limit: u8, now: u64) error{Busy}!void {
        assert(now == s.world.now());
        assert(limit <= sweep_mod.claim_max);
        // A sweep that never reads claims none.
        if (limit != 0) s.world.broken = true;
        if (s.out != null) return error.Busy;
        if (!s.world.calm and s.world.chance(5)) return error.Busy;
        s.* = .{ .world = s.world, .out = out, .limit = limit, .ready = s.world.tick + 1 + s.world.draw(store_ticks_max) };
    }
};

/// The read jobs as the sweep sees them: it must never call them.
const Reads = struct {
    world: *World,

    pub fn sweepRoom(r: *Reads, part: Part) u32 {
        assert(part == spec.part);
        r.world.broken = true;
        return 0;
    }

    pub fn sweepClaiming(r: *Reads, part: Part, limit: u32) void {
        assert(part == spec.part and limit <= sweep_mod.claim_max);
        r.world.broken = true;
    }

    pub fn sweepClaimed(r: *Reads, part: Part, limit: u32) void {
        assert(part == spec.part and limit <= sweep_mod.claim_max);
        r.world.broken = true;
    }

    pub fn requestSweep(r: *Reads, part: Part, character_id: u32, user_id: u64, now: u64, wall: i64) error{ Busy, CharacterIdInvalid, UserIdInvalid }!void {
        assert(part == spec.part and character_id > 0);
        assert(user_id > 0 and now > 0 and wall > 0);
        r.world.broken = true;
    }
};

const Workload = struct {
    world: World,
    store: Store,
    reads: Reads,
    sweep: sweep_mod.Sweep(Store, Reads),
};

/// The sum of `held` over the characters `pile` counts, for thing type `type_index`.
fn heldOf(w: *const World, pile: *const Pile, user: u32, type_index: u8, comptime field: []const u8) u32 {
    assert(type_index < types_max);
    assert(user < users_max);
    var total: u32 = 0;
    for (&w.characters, 0..) |*c, i| {
        if (counts(pile, user, @intCast(i))) total += @field(c, field)[type_index];
    }
    return total;
}

/// Whether the statement judges `pile` now: every character it counts has a whole read
/// shown newer than its last judgment, none given up since and none refused.
fn ready(w: *const World, pile: *const Pile, user: u32) bool {
    assert(user < users_max);
    assert(pile.alerts);
    for (&w.characters, 0..) |*c, i| {
        if (!counts(pile, user, @intCast(i))) continue;
        const at = c.shown_at orelse return false;
        if (c.failure or c.refused) return false;
        if (pile.judged_at) |judged| if (at <= judged) return false;
    }
    return true;
}

/// The check's view of the same: each counted character's latest read was whole (or
/// refused, with the refusal since cleared), its last whole one newer
/// than the last judgment, and what the reads showed is what the tables hold.
fn readsBear(w: *const World, pile: *const Pile, user: u32) bool {
    assert(user < users_max);
    assert(pile.alerts);
    for (&w.characters, 0..) |*c, i| {
        if (!counts(pile, user, @intCast(i))) continue;
        // A refused read stored nothing: once a new grant cleared the refusal, the whole
        // read before it still stands.
        if (c.refused or !(c.last == .whole or c.last == .refused)) return false;
        const at = c.whole_at orelse return false;
        if (pile.judged_at) |judged| if (at <= judged) return false;
        if (!std.mem.eql(u32, &c.seen, &c.shown)) return false;
    }
    return true;
}

/// Judges one stockpile as the statement does: tells each thing below its level not yet
/// told, in one message, and forgets the telling of each thing held in full.
fn judgePile(w: *World, pile: *Pile, user: u32, pile_index: u32) void {
    assert(user < users_max and pile_index < piles_max);
    assert(ready(w, pile, user));
    if (!readsBear(w, pile, user)) w.broken = true;
    var told: u32 = 0;
    var first: u8 = 0;
    for (&pile.things) |*thing| {
        const held = heldOf(w, pile, user, thing.type_index, "shown");
        if (held != heldOf(w, pile, user, thing.type_index, "seen")) w.broken = true;
        if (held < (thing.low orelse thing.wanted) and !thing.told) {
            if (!thing.may_tell) w.broken = true;
            thing.told = true;
            thing.may_tell = false;
            if (told == 0) first = thing.type_index;
            told += 1;
        } else if (held >= thing.wanted) {
            if (thing.told) w.counts.things_full_again += 1;
            thing.told = false;
            thing.may_tell = true;
        }
    }
    pile.judged_at = w.wall();
    w.counts.piles_judged += 1;
    if (told == 0) return;
    // One message for the stockpile, however many things it names.
    w.counts.alerts += 1;
    w.counts.things_told += told;
    if (told > 1) w.counts.alerts_of_several += 1;
    w.fold((@as(u64, user) << 16) | (@as(u64, pile_index) << 8) | (@as(u64, first) << 4) | told);
}

/// Judges and claims as the statement does, all at once: the due watches, oldest first,
/// and each stockpile of theirs once.
fn claim(w: *World) sweep_mod.Claimed {
    var due: [characters_max]bool = @splat(false);
    var judged: u8 = 0;
    while (judged < watch.judge_max) : (judged += 1) {
        var best: ?u32 = null;
        for (w.characters, 0..) |c, i| {
            const at = c.watch_due orelse continue;
            if (due[i] or at > w.wall()) continue;
            if (best == null or at < w.characters[best.?].watch_due.?) best = @intCast(i);
        }
        due[best orelse break] = true;
    }
    assert(judged <= characters_max);
    for (0..users_max) |user| {
        for (&w.piles[user], 0..) |*pile, pile_index| {
            if (!pile.alerts) continue;
            var asked = false;
            for (due, 0..) |is_due, i| asked = asked or (is_due and counts(pile, @intCast(user), @intCast(i)));
            if (!asked) continue;
            if (ready(w, pile, @intCast(user))) {
                judgePile(w, pile, @intCast(user), @intCast(pile_index));
            } else w.counts.piles_waiting += 1;
        }
    }
    for (&w.characters, due) |*c, is_due| {
        if (is_due) c.watch_due = w.wall() + gap_s;
    }
    w.counts.judged += judged;
    return .{ .rows = 0, .full = judged == watch.judge_max };
}

fn finishClaim(wl: *Workload) void {
    const w = &wl.world;
    const out = wl.store.out orelse return;
    assert(out == &wl.sweep.claimed);
    if (wl.store.ready > w.tick) return;
    wl.store.out = null;
    w.counts.claims += 1;
    if (!w.calm and w.chance(8)) {
        w.counts.claim_failures += 1;
        return wl.sweep.onClaimed(error.StoreFailed, w.now(), w.wall());
    }
    wl.sweep.onClaimed(claim(w), w.now(), w.wall());
}

/// Starts the inventory's own reads: in a storm now and then, in a calm after a rest.
fn startReads(w: *World) void {
    assert(w.tick > 0);
    for (&w.characters) |*c| {
        if (c.read_ready != null) continue;
        const start = if (w.calm) w.tick >= c.read_ended + calm_rest_ticks else w.chance(4);
        if (!start) continue;
        const ticks_max: u32 = if (w.calm) calm_read_ticks_max else read_ticks_max;
        c.read_ready = w.tick + 1 + w.draw(ticks_max);
        assert(c.read_ready.? > w.tick);
    }
}

/// Ends each read that is ready: whole, partial, failed, refused, or dropped once the
/// token or the tick is gone or EVE refused the last.
fn finishReads(w: *World) void {
    assert(w.tick > 0);
    for (&w.characters, 0..) |*c, i| {
        const at = c.read_ready orelse continue;
        if (at > w.tick) continue;
        c.read_ready = null;
        c.read_ended = w.tick;
        if (!c.token or !w.ticked[userOf(@intCast(i))] or c.refused) {
            w.counts.reads_dropped += 1;
            continue;
        }
        const roll = if (w.calm) 100 else w.draw(100);
        if (roll < 10) {
            w.counts.reads_failed += 1;
            c.failure = true;
            c.last = .failed;
        } else if (roll < 20) {
            // Some rows stored under a new read, which is never shown.
            w.counts.reads_partial += 1;
            c.failure = true;
            c.last = .partial;
        } else if (roll < 24) {
            w.counts.reads_refused += 1;
            c.refused = true;
            c.last = .refused;
        } else {
            w.counts.reads_whole += 1;
            c.shown = c.real;
            c.seen = c.real;
            c.shown_at = w.wall();
            c.whole_at = w.wall();
            c.failure = false;
            c.last = .whole;
        }
    }
}

/// A pilot's form: alerts on or off (on chooses the kind), who counts, a thing's amounts,
/// or a thing taken off and put back.
fn edit(w: *World) void {
    const user = w.draw(users_max);
    const pile = &w.piles[user][w.draw(piles_max)];
    const thing = &pile.things[w.draw(things_max)];
    switch (w.draw(5)) {
        0 => {
            pile.alerts = !pile.alerts;
            if (pile.alerts) w.chose[user] = true;
        },
        1 => pile.every = !pile.every,
        2 => pile.mask = @intCast(w.draw(1 << per_user)),
        3 => {
            thing.wanted = 1 + w.draw(wanted_max);
            thing.low = if (thing.wanted > 1 and w.chance(50)) 1 + w.draw(thing.wanted - 1) else null;
        },
        else => thing.* = .{ .type_index = thing.type_index, .wanted = thing.wanted, .low = thing.low },
    }
    assert(thing.low == null or thing.low.? < thing.wanted);
    w.counts.edits += 1;
}

fn storm(wl: *Workload) void {
    const w = &wl.world;
    assert(!w.calm);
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
    if (w.chance(40)) {
        const c = &w.characters[w.draw(characters_max)];
        c.real[w.draw(types_max)] = w.draw(held_max + 1);
    }
    if (w.chance(6)) edit(w);
    w.sync();
    if (w.chance(1)) restart(wl);
}

/// The calm's start: every choice and tick on, every token back, every refusal cleared by
/// a new grant.
fn settle(w: *World) void {
    assert(w.calm);
    w.chose = @splat(true);
    w.ticked = @splat(true);
    for (&w.characters) |*c| {
        c.token = true;
        c.refused = false;
    }
    w.calm_started = w.wall();
    w.sync();
    assert(w.calm_started > 0);
}

fn restart(wl: *Workload) void {
    const w = &wl.world;
    assert(!w.calm);
    if (wl.store.out != null and w.chance(50)) {
        _ = claim(w);
        w.counts.restarts_committed += 1;
    }
    initSweep(wl);
    w.counts.restarts += 1;
}

fn broke(comptime why: []const u8) Error {
    comptime assert(why.len > 0);
    std.debug.print("sim stockpile_alerts: {s}\n", .{why});
    return error.InvariantBroken;
}

/// By a calm's end every stockpile with alerts on and a character counted was judged since
/// the calm's middle: each thing below its level told, and none held in full.
fn checkCalm(w: *World) Error!void {
    assert(w.calm);
    const middle = w.calm_started + @as(i64, calm_ticks / 2) * tick_s;
    assert(middle < w.wall());
    for (&w.piles, 0..) |*piles, user| {
        for (piles) |*pile| {
            if (!pile.alerts) continue;
            if (!pile.every and pile.mask == 0) continue;
            const judged = pile.judged_at orelse return broke("a stockpile with alerts on was never judged in a calm");
            if (judged < middle) return broke("a stockpile with alerts on was not judged since the calm's middle");
            for (pile.things) |thing| {
                const held = heldOf(w, pile, @intCast(user), thing.type_index, "real");
                if (held < (thing.low orelse thing.wanted) and !thing.told) return broke("a thing short a while was never told");
                if (held >= thing.wanted and thing.told) return broke("a thing held in full is still told");
            }
        }
    }
    w.counts.calms_checked += 1;
}

fn initWorld(w: *World, seed: u64) void {
    w.* = .{
        .random = .init(seed ^ 0x5709),
        .tick = 0,
        .calm = false,
        .calm_started = 0,
        .broken = false,
        .characters = @splat(.{}),
        .piles = @splat(@splat(.{})),
        .chose = @splat(true),
        .ticked = @splat(true),
        .counts = .{},
    };
    for (&w.characters) |*c| {
        for (&c.real) |*held| held.* = w.draw(held_max + 1);
    }
    for (&w.piles) |*piles| {
        for (piles, 0..) |*pile, pile_index| {
            pile.alerts = true;
            for (&pile.things, 0..) |*thing, at| {
                const wanted = 1 + w.draw(wanted_max);
                thing.* = .{ .type_index = @intCast((at + pile_index) % types_max), .wanted = wanted };
            }
        }
    }
    w.sync();
    assert(w.counts.trace == fnv_offset);
}

fn runOnce(seed: u64, wl: *Workload) Error!Counts {
    const w = &wl.world;
    initWorld(w, seed);
    initSweep(wl);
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
            startReads(w);
            finishReads(w);
            finishClaim(wl);
            wl.sweep.tick(w.now());
            try checkTick(wl);
        }
        try checkCalm(w);
    }
    return w.counts;
}

fn initSweep(wl: *Workload) void {
    const w = &wl.world;
    wl.store = .{ .world = w };
    wl.reads = .{ .world = w };
    wl.sweep.init(&wl.store, &wl.reads, w.now());
    assert(!wl.sweep.claiming);
    assert(wl.store.out == null);
}

fn checkTick(wl: *const Workload) Error!void {
    const w = &wl.world;
    if (w.broken) return broke("something was told twice, told from a read that wasn't whole, or the sweep asked for a read");
    const sweep_counts = wl.sweep.counts;
    if (sweep_counts.started + sweep_counts.skipped != sweep_counts.claimed) return broke("a claimed character neither started nor skipped");
    if (sweep_counts.claimed != 0) return broke("the sweep that only judges claimed a character to read");
}

pub fn run(seed: u64) Error!Counts {
    const static = struct {
        var workload: Workload = undefined;
    };
    const first = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(first, again)) return broke("two runs of one seed differ");
    assert(first.trace != fnv_offset);
    return first;
}
