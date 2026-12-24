//! Character read workload for the simulation run.
//!
//! The real read jobs (src/esi/character_reads.zig) run through the real ESI queue
//! (src/esi/queue.zig) over a scripted outgoing pool that plays ESI, with a scripted
//! refresher that plays EVE's SSO, and store into a model of Postgres that applies each
//! statement's rules after a drawn delay: the guard on the token and the tick, the
//! triggers that delete what was read when a character, its token or its tick goes, and a
//! new grant clearing refused marks. Pilots tick and untick the feature, grant tokens that
//! cover all or some parts, revoke them at EVE, and remove and relink characters, also
//! while jobs run. ESI's answers change, so ETags bring 304s, and now and then ESI refuses
//! a part with a 403.
//!
//! The run alternates storms and calms. In a storm ESI answers 503s and loses answers, SSO
//! fails refreshes, Postgres fails jobs, and the process restarts now and then (jobs, the
//! queue and the refresher start over; a store job out may or may not have been
//! committed). A calm has none of these, and no pilot changes anything.
//!
//! Checked as the run goes:
//!   - every request is for a part its job's plan found ticked, granted and due, under
//!     that character's own access token;
//!   - nothing is asked for before its Expires and its gap, and never once refused;
//!   - no ETag outlives its rows, and nothing is stored for a character without its token
//!     and its tick;
//!   - in a calm, a read asked for every character reads every part that was wanted and
//!     due at the calm's start, within a bound;
//!   - the jobs' and the queue's own counts agree every tick.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const tls = cc.net.tls;
const esi = cc.esi;
const queue = esi.queue;
const parts = esi.character_parts;
const reads = esi.character_reads;
const seal = cc.tokens.seal;
const refresh = cc.tokens.refresh;

pub const Error = error{InvariantBroken};

const tick_ns: u64 = std.time.ns_per_s;
const ticks_total: u32 = 6 * 3_600;
const storm_ticks: u32 = 900;
const calm_ticks: u32 = 1_200;
/// A calm's reads are checked this long after it began. Reason: 64 characters in rounds
/// of 16, each job at most a refresh and five requests with their stores.
const calm_check_ticks: u32 = 600;
/// A calm's reads are asked for this long after it began, once every job the storm left
/// has ended. Reason: a job ends within its requests' deadlines and stores.
const calm_settle_ticks: u32 = 120;
const characters_max: u32 = 64;
const users_max: u32 = 16;
const id_base: u32 = 90_000_000;
const wall_base: i64 = 1_800_000_000;
const pending_max: u32 = 32;
const reply_ticks_max: u32 = 3;
const store_ticks_max: u32 = 2;
const lost_ticks: u32 = queue.live_deadline_ns / tick_ns + 5;
const parts_count: u32 = parts.all.len;
const all_scopes: u8 = (1 << parts_count) - 1;

comptime {
    assert(calm_settle_ticks + calm_check_ticks < calm_ticks);
    assert(calm_settle_ticks > lost_ticks + 10 * (reply_ticks_max + store_ticks_max + 2));
    assert(id_base + characters_max <= parts.id_max);
    assert(characters_max % users_max == 0);
}

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

pub const Counts = struct {
    requests: u64 = 0,
    queue_full: u64 = 0,
    asked: u64 = 0,
    answered_200: u64 = 0,
    answered_304: u64 = 0,
    answered_403: u64 = 0,
    unavailable: u64 = 0,
    lost: u64 = 0,
    refreshed: u64 = 0,
    refresh_refused: u64 = 0,
    refresh_failed: u64 = 0,
    stored: u64 = 0,
    guard_stopped: u64 = 0,
    store_failures: u64 = 0,
    unticks: u64 = 0,
    removals: u64 = 0,
    grants: u64 = 0,
    partial_grants: u64 = 0,
    revokes: u64 = 0,
    restarts: u64 = 0,
    restarts_committed: u64 = 0,
    calms_checked: u64 = 0,
    trace: u64 = fnv_offset,
};

const Row = struct { read_at: i64, expires_at: i64, refused: bool, etag: u32 };

const Character = struct {
    linked: bool = true,
    token: bool = false,
    scopes: u8 = 0,
    stamp: i64 = 0,
    revoked: bool = false,
    rows: [parts_count]?Row = @splat(null),
    data: [parts_count]bool = @splat(false),
    /// ESI's current version of each part; its ETag is "v<version>".
    version: [parts_count]u32 = @splat(1),
};

/// What a job's plan found, kept by slot for the checks.
const Snapshot = struct { character: u32 = 0, due: u8 = 0, live: bool = false };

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
        const lost = w.phase == .storm and w.chance(8);
        pool.pending[pool.len] = .{ .tag = tag, .request = request, .ready = w.tick + if (lost) lost_ticks else 1 + w.draw(reply_ticks_max), .lost = lost };
        pool.len += 1;
    }
};

const Refreshing = struct { tag: u64 = 0, character: u32 = 0, ready: u32 = 0, outcome: refresh.Outcome = .failed, out: bool = false };

/// Plays the refresher: the same calls as src/tokens/refresh.zig, with EVE's answer drawn.
const Refresher = struct {
    world: *World,
    slots: [refresh.refreshes_max]Refreshing = @splat(.{}),
    sealed: seal.Sealed = std.mem.zeroes(seal.Sealed),
    access: [16]u8 = undefined,

    pub fn start(r: *Refresher, tag: u64, character_id: u64, stored: seal.Stored, stored_at_us: i64) refresh.StartError!u32 {
        assert(stored.ciphertext.len > 0 and stored_at_us > 0);
        for (&r.slots) |*slot| if (slot.out and slot.character == character_id) return error.InFlight;
        const index = for (&r.slots, 0..) |*slot, at| {
            if (!slot.out) break at;
        } else return error.Busy;
        const w = r.world;
        const c = &w.characters[character_id - id_base];
        const outcome: refresh.Outcome = if (c.revoked) .refused else if (w.phase == .storm and w.chance(15)) .failed else .refreshed;
        r.slots[index] = .{ .tag = tag, .character = @intCast(character_id), .ready = w.tick + 1 + w.draw(reply_ticks_max), .outcome = outcome, .out = true };
        return @intCast(index);
    }

    pub fn finish(r: *Refresher, tag: u64, fetched: tls.FetchError!u32, now_unix: i64) ?u32 {
        _ = fetched catch {};
        assert(now_unix >= wall_base);
        for (&r.slots, 0..) |*slot, at| if (slot.out and slot.tag == tag) return @intCast(at);
        return null;
    }

    pub fn result(r: *Refresher, index: u32) refresh.Result {
        const slot = &r.slots[index];
        assert(slot.out);
        r.sealed.len = 1;
        const access = std.fmt.bufPrint(&r.access, "tok{d}", .{slot.character}) catch unreachable;
        return .{
            .character_id = slot.character,
            .outcome = slot.outcome,
            .stored_at_us = 0,
            .sealed = if (slot.outcome == .refreshed) &r.sealed else null,
            .access = if (slot.outcome == .refreshed) access else "",
        };
    }

    pub fn release(r: *Refresher, index: u32) void {
        assert(r.slots[index].out);
        r.slots[index] = .{};
    }
};

const StoreSlot = struct { job: ?reads.Job = null, ready: u32 = 0, user: u64 = 0, copy: CopiedPlan = .{} };
const CopiedPlan = struct { out: ?*esi.character_store.Planned = null };

const Store = struct {
    world: *World,
    slots: [reads.running_max]StoreSlot = @splat(.{}),

    pub fn submit(s: *Store, slot: u8, job: reads.Job, now: u64) error{Busy}!void {
        assert(now == s.world.now());
        assert(s.slots[slot].job == null);
        if (s.world.phase == .storm and s.world.chance(5)) return error.Busy;
        s.slots[slot] = .{ .job = job, .ready = s.world.tick + 1 + s.world.draw(store_ticks_max) };
    }
};

const Phase = enum { storm, calm };

const World = struct {
    random: std.Random.DefaultPrng,
    tick: u32,
    phase: Phase,
    phase_end: u32,
    stamps: i64,
    characters: [characters_max]Character,
    ticked: [users_max]bool,
    /// Each character's last plan: one job a character runs at a time.
    snapshots: [characters_max]Snapshot,
    /// What was wanted and due for each character at a calm's start.
    calm_due: [characters_max]u8,
    calm_start: u32,
    calm_checked: bool,
    broken: bool,
    counts: Counts,

    fn draw(w: *World, below: u32) u32 {
        assert(below > 0);
        return w.random.random().uintLessThan(u32, below);
    }

    fn chance(w: *World, percent: u32) bool {
        assert(percent <= 100);
        return w.draw(100) < percent;
    }

    fn now(w: *const World) u64 {
        return @as(u64, w.tick) * tick_ns + 1;
    }

    fn wall(w: *const World) i64 {
        return wall_base + w.tick;
    }

    fn fold(w: *World, value: u64) void {
        w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
    }

    fn fail(w: *World, comptime format: []const u8, args: anytype) void {
        std.debug.print("sim character_reads: tick {d}: " ++ format ++ "\n", .{w.tick} ++ args);
        w.broken = true;
    }

    fn userOf(index: u32) u64 {
        return index % users_max + 1;
    }

    /// What the triggers delete: every row read for the character.
    fn forget(w: *World, index: u32) void {
        const c = &w.characters[index];
        c.rows = @splat(null);
        c.data = @splat(false);
    }

    fn guard(w: *const World, index: u32) bool {
        const c = &w.characters[index];
        return c.linked and c.token and w.ticked[userOf(index) - 1];
    }

    /// Parts wanted and due at `wall`, by the rules, worked out here on their own.
    fn wantedDue(w: *const World, index: u32, at: i64) u8 {
        const c = &w.characters[index];
        if (!c.linked or !c.token or !w.ticked[userOf(index) - 1]) return 0;
        var due: u8 = 0;
        for (0..parts_count) |p| {
            if (c.scopes & (@as(u8, 1) << @intCast(p)) == 0) continue;
            const gap: i64 = if (p == 2 or p == 3) 60 else 300;
            const ok = if (c.rows[p]) |row| !row.refused and at >= row.expires_at and at >= row.read_at + gap else true;
            if (ok) due |= @as(u8, 1) << @intCast(p);
        }
        return due;
    }

    /// A request reached ESI: checked against its character's last plan.
    fn onAsked(w: *World, bytes: []const u8) void {
        w.counts.asked += 1;
        const id = std.fmt.parseInt(u32, between(bytes, "/characters/", "/"), 10) catch unreachable;
        const part = partOf(bytes);
        const index = id - id_base;
        const snapshot = w.snapshots[index];
        if (!snapshot.live) return w.fail("{d} asked with no plan", .{id});
        if (snapshot.due & (@as(u8, 1) << @intCast(part)) == 0) w.fail("{d} part {d} asked, not wanted and due at plan", .{ id, part });
        var expected: [32]u8 = undefined;
        const token = std.fmt.bufPrint(&expected, "Bearer tok{d}\r\n", .{id}) catch unreachable;
        if (std.mem.find(u8, bytes, token) == null) w.fail("{d} asked without its own token", .{id});
        w.fold(id *% 31 +% part);
    }

    fn checkRows(w: *World) void {
        for (&w.characters, 0..) |*c, index| {
            for (0..parts_count) |p| {
                const row = c.rows[p] orelse continue;
                if (row.etag != 0 and !c.data[p]) w.fail("{d} part {d}: an ETag without rows", .{ id_base + index, p });
                if (c.data[p] and !w.guard(@intCast(index))) w.fail("{d} part {d}: rows without token or tick", .{ id_base + index, p });
                if (c.data[p] and c.scopes & (@as(u8, 1) << @intCast(p)) == 0) w.fail("{d} part {d}: rows its token doesn't grant", .{ id_base + index, p });
            }
        }
    }
};

fn between(bytes: []const u8, before: []const u8, after: []const u8) []const u8 {
    const from = std.mem.find(u8, bytes, before).? + before.len;
    const to = std.mem.findPos(u8, bytes, from, after).?;
    return bytes[from..to];
}

fn partOf(bytes: []const u8) u32 {
    const head = bytes[0..std.mem.find(u8, bytes, " HTTP/1.1").?];
    for (parts.all, 0..) |part, index| {
        const info = part.routeOf().info();
        if (std.mem.endsWith(u8, head, info.after)) return @intCast(index);
    }
    unreachable;
}

const Workload = struct {
    world: World,
    pool: Pool,
    refresher: Refresher,
    store: Store,
    buffers: [queue.out_max]queue.Buffers,
    q: queue.Queue(Pool),
    jobs: reads.Reads(Store, Refresher, queue.Queue(Pool)),
};

fn start(wl: *Workload) void {
    wl.pool = .{ .world = &wl.world };
    wl.refresher = .{ .world = &wl.world };
    wl.store = .{ .world = &wl.world };
    wl.q.init(&wl.pool, &wl.buffers);
    for (parts.all) |part| wl.q.limits.assumeNoBucket(part.routeOf());
    wl.jobs.init(&wl.store, &wl.refresher, &wl.q);
}

fn restart(wl: *Workload) void {
    const w = &wl.world;
    w.counts.restarts += 1;
    for (&wl.store.slots) |*slot| {
        if (slot.job != null and w.chance(50)) {
            w.counts.restarts_committed += 1;
            _ = apply(w, slot.job.?);
        }
    }
    start(wl);
    w.fold(0x5e57);
}

fn bodyOf(part: u32, version: u32, out: []u8) []const u8 {
    return switch (part) {
        0 => std.fmt.bufPrint(out, "{{\"skills\":[{{\"skill_id\":3300,\"trained_skill_level\":{d},\"active_skill_level\":1,\"skillpoints_in_skill\":{d}}}],\"total_sp\":{d}}}", .{ version % 6, version, version }),
        1 => std.fmt.bufPrint(out, "[{{\"queue_position\":0,\"skill_id\":3300,\"finished_level\":{d},\"start_date\":\"2026-12-24T03:57:00Z\",\"finish_date\":\"2027-01-0{d}T00:00:00Z\"}},{{\"queue_position\":1,\"skill_id\":3301,\"finished_level\":1}}]", .{ version % 6, 1 + version % 9 }),
        2 => std.fmt.bufPrint(out, "{{\"solar_system_id\":{d}}}", .{30000000 + version}),
        3 => std.fmt.bufPrint(out, "{{\"ship_type_id\":{d},\"ship_name\":\"S{d}\"}}", .{ 600 + version, version }),
        else => std.fmt.bufPrint(out, "{d}.{d:0>2}", .{ version, version % 100 }),
    } catch unreachable;
}

fn replyTo(w: *World, bytes: []const u8, out: []u8) u32 {
    const index = (std.fmt.parseInt(u32, between(bytes, "/characters/", "/"), 10) catch unreachable) - id_base;
    const part = partOf(bytes);
    const c = &w.characters[index];
    var date: [29]u8 = undefined;
    httpDate(w.wall() + w.draw(400), &date);
    var etag: [16]u8 = undefined;
    const current = std.fmt.bufPrint(&etag, "\"v{d}\"", .{c.version[part]}) catch unreachable;
    if (w.chance(3)) {
        w.counts.answered_403 += 1;
        return @intCast((std.fmt.bufPrint(out, "HTTP/1.1 403 Forbidden\r\nContent-Length: 2\r\n\r\n{{}}", .{}) catch unreachable).len);
    }
    if (std.mem.find(u8, bytes, current) != null) {
        w.counts.answered_304 += 1;
        return @intCast((std.fmt.bufPrint(out, "HTTP/1.1 304 Not Modified\r\nExpires: {s}\r\nETag: {s}\r\n\r\n", .{ &date, current }) catch unreachable).len);
    }
    w.counts.answered_200 += 1;
    var body: [256]u8 = undefined;
    const text = bodyOf(part, c.version[part], &body);
    const head = std.fmt.bufPrint(out, "HTTP/1.1 200 OK\r\nExpires: {s}\r\nETag: {s}\r\nContent-Length: {d}\r\n\r\n", .{ &date, current, text.len }) catch unreachable;
    @memcpy(out[head.len..][0..text.len], text);
    return @intCast(head.len + text.len);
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
        } else if (w.phase == .storm and w.chance(15)) {
            w.counts.unavailable += 1;
            const text = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n";
            @memcpy(p.request.response[0..text.len], text);
            wl.q.onDone(p.tag, text.len, w.now());
        } else {
            wl.q.onDone(p.tag, replyTo(w, p.request.bytes, p.request.response), w.now());
        }
        w.fold(p.tag);
    }
    for (&wl.refresher.slots) |*slot| {
        if (!slot.out or slot.ready > w.tick) continue;
        switch (slot.outcome) {
            .refreshed => w.counts.refreshed += 1,
            .refused => w.counts.refresh_refused += 1,
            .failed => w.counts.refresh_failed += 1,
        }
        if (!wl.jobs.onFetched(slot.tag, 0, w.now(), w.wall())) w.fail("refresh {x} not taken", .{slot.tag});
    }
}

/// Runs a store job as Postgres would, now; returns its row count.
fn apply(w: *World, job: reads.Job) u32 {
    switch (job) {
        .plan => |plan| {
            const index = plan.character_id - id_base;
            const c = &w.characters[index];
            if (!c.linked or !c.token or World.userOf(index) != plan.user_id) return 0;
            plan.out.* = .{ .version = 1, .ciphertext_len = 1, .stored_at_us = c.stamp, .scopes = c.scopes, .ticked = w.ticked[World.userOf(index) - 1] };
            for (0..parts_count) |p| {
                const row = c.rows[p] orelse continue;
                const out = &plan.out.parts[p];
                out.stored = .{ .read_at = row.read_at, .expires_at = row.expires_at, .refused = row.refused };
                if (row.etag != 0) out.etag_len = @intCast((std.fmt.bufPrint(&out.etag, "\"v{d}\"", .{row.etag}) catch unreachable).len);
            }
            return 1;
        },
        .refreshed => |r| {
            const c = &w.characters[r.character_id - id_base];
            if (!c.token or c.stamp != r.stored_at_us) return 0;
            w.stamps += 1;
            c.stamp = w.stamps;
            return 1;
        },
        .forget => |f| {
            const c = &w.characters[f.character_id - id_base];
            if (!c.token or c.stamp != f.stored_at_us) return 0;
            c.token = false;
            w.forget(f.character_id - id_base);
            return 1;
        },
        .unchanged => |u| {
            const row = &(w.characters[u.character_id - id_base].rows[@backingInt(u.part)] orelse return 0);
            if (row.refused) return 0;
            row.expires_at = u.expires;
            row.read_at = w.wall();
            return 1;
        },
        .refused => |r| {
            const c = &w.characters[r.character_id - id_base];
            const p = @backingInt(r.part);
            if (!w.guard(r.character_id - id_base) or World.userOf(r.character_id - id_base) != r.user_id) return 0;
            if (c.scopes & (@as(u8, 1) << @intCast(p)) == 0) return 0;
            if (c.rows[p]) |*row| row.refused = true else c.rows[p] = .{ .read_at = w.wall(), .expires_at = w.wall(), .refused = true, .etag = 0 };
            return 1;
        },
        inline .skills, .queue, .location, .ship, .wallet => |stored, tag| {
            const meta = stored.meta;
            const index = meta.character_id - id_base;
            const p: u32 = @backingInt(@field(parts.Part, if (tag == .queue) "skillqueue" else @tagName(tag)));
            // The guard: token, tick, the same person, and the part's scope still granted.
            if (!w.guard(index) or World.userOf(index) != meta.user_id) return 0;
            if (w.characters[index].scopes & (@as(u8, 1) << @intCast(p)) == 0) return 0;
            const etag: u32 = if (meta.etag) |text| std.fmt.parseInt(u32, text[2 .. text.len - 1], 10) catch unreachable else 0;
            w.characters[index].rows[p] = .{ .read_at = w.wall(), .expires_at = meta.expires, .refused = false, .etag = etag };
            w.characters[index].data[p] = true;
            return 1;
        },
    }
}

fn finishJobs(wl: *Workload) void {
    const w = &wl.world;
    for (&wl.store.slots, 0..) |*slot, index| {
        const job = slot.job orelse continue;
        if (slot.ready > w.tick) continue;
        slot.job = null;
        if (w.phase == .storm and w.chance(8)) {
            w.counts.store_failures += 1;
            wl.jobs.onStored(@intCast(index), error.StoreFailed, w.now(), w.wall());
            continue;
        }
        if (job == .plan) w.snapshots[job.plan.character_id - id_base] = .{ .character = job.plan.character_id - id_base, .due = w.wantedDue(job.plan.character_id - id_base, w.wall()), .live = true };
        const rows = apply(w, job);
        switch (job) {
            .plan, .refreshed, .forget => {},
            else => if (rows == 0) {
                w.counts.guard_stopped += 1;
            } else {
                w.counts.stored += 1;
            },
        }
        w.fold((@as(u64, rows) << 8) | index);
        wl.jobs.onStored(@intCast(index), rows, w.now(), w.wall());
    }
}

/// Pilots change things: only in a storm, so a calm's check holds still.
fn worldEvents(wl: *Workload) void {
    const w = &wl.world;
    if (w.phase == .calm) return;
    const index = w.draw(characters_max);
    const c = &w.characters[index];
    switch (w.draw(40)) {
        0 => {
            const user = w.draw(users_max);
            if (w.ticked[user]) {
                w.counts.unticks += 1;
                for (0..characters_max) |i| if (World.userOf(@intCast(i)) == user + 1) w.forget(@intCast(i));
            }
            w.ticked[user] = !w.ticked[user];
        },
        1 => if (c.linked) {
            w.counts.removals += 1;
            c.linked = false;
            c.token = false;
            w.forget(index);
        } else {
            c.* = .{ .version = c.version };
        },
        2, 3 => if (c.linked) grant(w, index),
        4 => if (c.token) {
            w.counts.revokes += 1;
            c.revoked = true;
        },
        else => {},
    }
    c.version[w.draw(parts_count)] += @intFromBool(w.chance(20));
    w.fold(index);
}

/// A login stores a token: a new row, or one that replaces a row whose scopes it covers.
fn grant(w: *World, index: u32) void {
    const c = &w.characters[index];
    const scopes: u8 = if (w.chance(70)) all_scopes else @intCast(1 + w.draw(all_scopes));
    if (c.token and c.scopes & scopes != c.scopes) return;
    w.counts.grants += 1;
    if (scopes != all_scopes) w.counts.partial_grants += 1;
    w.stamps += 1;
    c.* = .{ .token = true, .scopes = scopes, .stamp = w.stamps, .rows = c.rows, .data = c.data, .version = c.version };
    // A new grant clears refused marks.
    for (&c.rows) |*row| if (row.*) |*r| {
        r.refused = false;
    };
}

fn requestReads(wl: *Workload, every: bool) void {
    const w = &wl.world;
    const draws: u32 = if (every) characters_max else 2;
    for (0..draws) |i| {
        const index: u32 = if (every) @intCast(i) else w.draw(characters_max);
        if (!w.characters[index].linked) continue;
        w.counts.requests += 1;
        _ = wl.jobs.request(id_base + index, World.userOf(index)) catch {
            w.counts.queue_full += 1;
        };
    }
}

fn beginCalm(wl: *Workload) void {
    const w = &wl.world;
    // A calm starts clean: what the storm left out settles first.
    assert(w.tick == w.phase_end - calm_ticks + calm_settle_ticks);
    w.calm_start = w.tick;
    w.calm_checked = false;
    for (0..characters_max) |index| w.calm_due[index] = w.wantedDue(@intCast(index), w.wall());
    requestReads(wl, true);
}

fn checkCalm(w: *World) void {
    for (&w.characters, 0..) |*c, index| {
        if (c.revoked) continue;
        for (0..parts_count) |p| {
            if (w.calm_due[index] & (@as(u8, 1) << @intCast(p)) == 0) continue;
            const row = c.rows[p] orelse {
                w.fail("{d} part {d}: due at the calm's start, never read", .{ id_base + index, p });
                continue;
            };
            if (!row.refused and row.read_at < wall_base + w.calm_start) w.fail("{d} part {d}: due at the calm's start, not read since", .{ id_base + index, p });
        }
    }
    w.counts.calms_checked += 1;
    w.calm_checked = true;
}

fn step(wl: *Workload) Error!void {
    const w = &wl.world;
    if (w.tick == w.phase_end) {
        w.phase = if (w.phase == .storm) .calm else .storm;
        w.phase_end = w.tick + if (w.phase == .storm) storm_ticks else calm_ticks;
    }
    if (w.phase == .calm and w.tick == w.phase_end - calm_ticks + calm_settle_ticks) beginCalm(wl);
    worldEvents(wl);
    if (w.phase == .storm) requestReads(wl, false);
    if (w.phase == .storm and w.draw(1000) < 3) restart(wl);
    deliver(wl);
    wl.q.tick(w.now());
    var taken: u32 = 0;
    while (wl.q.nextAnswer()) |answer| : (taken += 1) {
        assert(taken < queue.open_max);
        if (!reads.isEsiTag(answer.tag)) w.fail("answer under tag {x}", .{answer.tag});
        wl.jobs.onAnswer(answer, w.now(), w.wall());
    }
    wl.jobs.tick(w.now(), w.wall());
    finishJobs(wl);
    wl.q.checkInvariants();
    wl.jobs.checkInvariants();
    w.checkRows();
    if (w.phase == .calm and !w.calm_checked and w.tick == w.calm_start + calm_check_ticks) checkCalm(w);
    w.tick += 1;
    if (w.broken) return error.InvariantBroken;
}

fn runOnce(seed: u64, wl: *Workload) Error!Counts {
    const w = &wl.world;
    w.random = .init(seed);
    w.tick = 0;
    w.phase = .storm;
    w.phase_end = storm_ticks;
    w.stamps = 0;
    w.broken = false;
    w.counts = .{};
    w.calm_checked = true;
    w.snapshots = @splat(.{});
    for (&w.characters) |*c| c.* = .{};
    for (&w.ticked, 0..) |*ticked, user| ticked.* = user % 4 != 0;
    for (0..characters_max) |index| if (index % 5 != 0) grant(w, @intCast(index));
    start(wl);
    while (w.tick < ticks_total) try step(wl);
    const c = w.counts;
    if (c.calms_checked == 0 or c.answered_304 == 0 or c.answered_403 == 0 or c.guard_stopped == 0) return error.InvariantBroken;
    if (c.refresh_refused == 0 or c.partial_grants == 0 or c.restarts == 0) return error.InvariantBroken;
    return c;
}

pub fn run(seed: u64) Error!Counts {
    // The workload holds the queue, its buffers and the jobs: keep it off the stack.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    return counts;
}
