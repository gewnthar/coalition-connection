//! Simulation of corporation project alerts (roadmap core 74, second part): the real
//! reads of a corporation's projects (src/esi/projects_walk.zig and the real page and
//! detail readers) against a scripted ESI and a model of migration 31's store, and a
//! model of the judging statement (src/alerts/projects_watch.zig) on what the reads
//! stored.
//!
//! The world: two corporations; four characters of three people, one of them an alt of
//! another's, each watching its corporation's projects. Projects come, move on and end;
//! ESI's list goes by a cursor, and a project that changed comes again later, also while
//! a read is between two pages; ESI goes down, refuses a kept cursor, or runs past the
//! pages a read takes; a project's end moves; a pilot changes corporation; a person
//! unticks Corporation projects while a read runs and ticks it again; the server restarts
//! mid-read. The model store makes every check the real statements make: the token's
//! tick, the corporation now, the read number still the latest.
//!
//! Checked every step: no alert is told twice for one person, project and event; nobody is
//! told about another corporation's projects; a watch is judged only on a read whole since
//! it was claimed; a quiet read and a first look tell nothing; an ending is told only on
//! details read since it came near. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const projects = cc.esi.projects;
const walk_mod = cc.esi.projects_walk;
const store_mod = cc.esi.projects_store;
const answer = cc.esi.answer;
const Event = cc.alerts.kinds.Event;
const State = projects.State;

pub const Error = error{InvariantBroken};

const ticks_total: u32 = 6_000;
const characters_count: u32 = 4;
const corps = [_]u32{ 98_000_001, 98_000_002 };
/// Projects one corporation holds in the model, and how many ESI gives a page: a list
/// read whole from its start runs past the pages a read takes.
const projects_max: u32 = 36;
const page_rows: u32 = 3;
const alerts_max: u32 = 4_096;
const day_s: i64 = 86_400;
const soon_s: i64 = store_mod.ending_s + store_mod.round_s;

comptime {
    assert(projects_max > walk_mod.pages_max * page_rows);
    assert(page_rows <= projects.page_rows_max);
}

pub const Counts = struct {
    trace: u64 = 0xcbf2_9ce4_8422_2325,
    reads: u64 = 0,
    switched: u64 = 0,
    stopped: u64 = 0,
    gone: u64 = 0,
    esi_down: u64 = 0,
    restarts: u64 = 0,
    too_many: u64 = 0,
    abandoned: u64 = 0,
    moves: u64 = 0,
    unticks: u64 = 0,
    ends_moved: u64 = 0,
    details: u64 = 0,
    judged: u64 = 0,
    noted: u64 = 0,
    told: u64 = 0,
    told_ending: u64 = 0,
};

const Character = struct { id: u32, user: u32, corp: u32 };

/// A project as ESI holds it.
const Esi = struct {
    state: State = .active,
    current: u64 = 0,
    desired: u64 = 100,
    ends: i64 = 0,
    /// Its place in ESI's list: the change number it last changed at.
    changed: u32 = 0,
};

/// A project as the store keeps it.
const Kept = struct {
    index: u32,
    state: State,
    current: u64,
    desired: u64,
    ends: ?i64 = null,
    detail_at: ?i64 = null,
};

/// One corporation's projects at ESI, and its list in the store.
const Corp = struct {
    esi: [projects_max]Esi = undefined,
    count: u32 = 0,
    changes: u32 = 0,
    latest: u64 = 0,
    after: u32 = 0,
    quiet: bool = true,
    shown_tick: ?u32 = null,
    shown_quiet: bool = true,
    kept: [projects_max]Kept = undefined,
    kept_count: u32 = 0,
    listed: bool = false,
};

/// A watch: the corporation it last noted, and what it was told of each corporation's
/// projects, which it keeps when its character moves, as the states do by project.
const Watch = struct {
    noted: ?u32 = null,
    told: [corps.len][projects_max]u16 = @splat(@splat(0)),
};

/// An alert, by person and project. A person's watches that went with an untick, or a
/// corporation's list that went with its last watcher, start again: what they tell anew
/// is a new watch's, and its generation says so.
const Alert = struct { user: u32, user_generation: u32, corp: u32, corp_generation: u32, project: u32, event: u8 };

const World = struct {
    random: std.Random,
    tick: u32 = 0,
    characters: [characters_count]Character = .{
        .{ .id = 90_000_001, .user = 1, .corp = corps[0] },
        .{ .id = 90_000_002, .user = 1, .corp = corps[0] },
        .{ .id = 90_000_003, .user = 2, .corp = corps[0] },
        .{ .id = 90_000_004, .user = 3, .corp = corps[1] },
    },
    ticked: [4]bool = @splat(true),
    user_generations: [4]u32 = @splat(0),
    corp_generations: [corps.len]u32 = @splat(0),
    corps: [corps.len]Corp = @splat(.{}),
    watches: [characters_count]Watch = @splat(.{}),
    alerts: [alerts_max]Alert = undefined,
    alerts_count: u32 = 0,
    counts: Counts = .{},
    walk: walk_mod.Walk = .{},
    body: [16 * 1024]u8 = undefined,

    fn wall(w: *const World) i64 {
        assert(w.tick <= ticks_total);
        return 1_800_000_000 + @as(i64, w.tick) * 60;
    }

    fn fold(w: *World, value: u64) void {
        w.counts.trace = (w.counts.trace ^ value) *% 0x100_0000_01b3;
        assert(w.counts.trace != 0 or value != 0);
    }

    fn corpIndex(corp: u32) u32 {
        const result: u32 = if (corp == corps[0]) 0 else 1;
        assert(corps[result] == corp);
        return result;
    }
};

fn uuid(corp: u32, index: u32) [projects.uuid_size]u8 {
    var id: [projects.uuid_size]u8 = undefined;
    _ = std.fmt.bufPrint(&id, "00000000-0000-0000-{x:0>4}-{x:0>12}", .{ corp - 98_000_000, index }) catch unreachable;
    assert(cc.esi.route.uuidValid(&id));
    return id;
}

fn touch(c: *Corp, at: u32) void {
    assert(at < c.count);
    c.changes += 1;
    c.esi[at].changed = c.changes;
}

/// The world moves: a project comes, one moves on or ends, an end moves.
fn moveCorp(w: *World, c: *Corp) void {
    if (c.count < projects_max and w.random.uintLessThan(u8, 25) == 0) {
        c.esi[c.count] = .{ .ends = w.wall() + w.random.intRangeAtMost(i64, 3_600, 3 * day_s), .desired = 100 };
        c.count += 1;
        touch(c, c.count - 1);
    }
    if (c.count == 0 or w.random.uintLessThan(u8, 4) != 0) return;
    const at = w.random.uintLessThan(u32, c.count);
    const p = &c.esi[at];
    if (p.state != .active) return;
    p.current = @min(p.desired, p.current + w.random.uintAtMost(u64, 30));
    if (p.current == p.desired) p.state = .completed;
    if (w.random.uintLessThan(u8, 20) == 0) p.state = if (w.random.boolean()) .closed else .expired;
    if (w.wall() >= p.ends and p.state == .active) p.state = .expired;
    touch(c, at);
}

fn writeProject(writer: *std.Io.Writer, corp: u32, index: u32, p: *const Esi, details: bool) void {
    const id = uuid(corp, index);
    writer.print("{{\"id\":\"{s}\",\"name\":\"Project {d}\",\"state\":\"{s}\",\"progress\":{{\"current\":{d},\"desired\":{d}}}," ++
        "\"last_modified\":\"2026-12-26T10:00:00Z\"", .{ &id, index, p.state.label(), p.current, p.desired }) catch unreachable;
    if (details) writer.print(",\"details\":{{\"career\":\"Explorer\",\"created\":\"2026-12-26T10:00:00Z\",\"description\":\"d\",\"expires\":\"{f}\"}}", .{Date{ .unix = p.ends }}) catch unreachable;
    writer.writeByte('}') catch unreachable;
}

/// ESI's answer to a page after `after`: the projects changed since, in the order they
/// changed, and the cursor of the last; a kept cursor is refused now and then.
fn esiPage(w: *World, corp: u32, cursor: []const u8, response: *answer.Response) bool {
    const c = &w.corps[World.corpIndex(corp)];
    if (w.random.uintLessThan(u8, 40) == 0) {
        w.counts.esi_down += 1;
        return false;
    }
    const after = std.fmt.parseInt(u32, cursor, 10) catch return false;
    if (after > 0 and w.random.uintLessThan(u8, 30) == 0) {
        response.* = .{ .status = 400, .body = "{\"error\":\"cursor\"}", .headers = .{} };
        return true;
    }
    var writer: std.Io.Writer = .fixed(&w.body);
    writer.writeAll("{\"projects\":[") catch unreachable;
    var last = after;
    var written: u32 = 0;
    var seq = after + 1;
    while (seq <= c.changes and written < page_rows) : (seq += 1) {
        for (c.esi[0..c.count], 0..) |*p, index| {
            if (p.changed != seq) continue;
            if (written > 0) writer.writeByte(',') catch unreachable;
            writeProject(&writer, corp, @intCast(index), p, false);
            written += 1;
            last = seq;
        }
    }
    writer.print("],\"cursor\":{{\"after\":\"{d}\"}}}}", .{last}) catch unreachable;
    response.* = .{ .status = 200, .body = writer.buffered(), .headers = .{ .expires = "Sat, 26 Dec 2026 10:05:00 GMT" } };
    return true;
}

fn esiDetail(w: *World, corp: u32, id: *const [projects.uuid_size]u8, response: *answer.Response) bool {
    const c = &w.corps[World.corpIndex(corp)];
    if (w.random.uintLessThan(u8, 40) == 0) return false;
    for (c.esi[0..c.count], 0..) |*p, index| {
        if (!std.mem.eql(u8, &uuid(corp, @intCast(index)), id)) continue;
        // Its creator moves the end now and then.
        if (p.state == .active and w.random.uintLessThan(u8, 10) == 0) {
            p.ends += w.random.intRangeAtMost(i64, -3_600, day_s);
            w.counts.ends_moved += 1;
        }
        var writer: std.Io.Writer = .fixed(&w.body);
        writeProject(&writer, corp, @intCast(index), p, true);
        response.* = .{ .status = 200, .body = writer.buffered(), .headers = .{} };
        return true;
    }
    response.* = .{ .status = 404, .body = "", .headers = .{} };
    return true;
}

const Date = struct {
    unix: i64,
    pub fn format(d: Date, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(d.unix >= 0);
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(d.unix) };
        const day = epoch.getEpochDay().calculateYearDay();
        const md = day.calculateMonthDay();
        const s = epoch.getDaySeconds();
        try writer.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ day.year, md.month.numeric(), md.day_index + 1, s.getHoursIntoDay(), s.getMinutesIntoHour(), s.getSecondsIntoMinute() });
    }
};

/// The store's guard: the person's tick and the character's corporation now.
fn guard(w: *const World, character: u32, corp: u32) bool {
    const ch = w.characters[character];
    assert(corp == corps[0] or corp == corps[1]);
    return w.ticked[ch.user] and ch.corp == corp;
}

fn indexOf(head_corp: u32, id: *const [projects.uuid_size]u8) ?u32 {
    var index: u32 = 0;
    while (index < projects_max) : (index += 1) {
        if (std.mem.eql(u8, &uuid(head_corp, index), id)) return index;
    }
    return null;
}

fn keep(c: *Corp, index: u32, row: *const projects.Project) void {
    var at: u32 = 0;
    while (at < c.kept_count and c.kept[at].index != index) : (at += 1) {}
    if (at == c.kept_count) {
        c.kept[at] = .{ .index = index, .state = row.state, .current = row.current, .desired = row.desired };
        c.kept_count += 1;
    }
    c.kept[at].state = row.state;
    c.kept[at].current = row.current;
    c.kept[at].desired = row.desired;
}

/// Plays one store job as Postgres would; returns its row count.
fn apply(w: *World, character: u32, job: walk_mod.Job) u32 {
    const corp = w.characters[character].corp;
    const c = &w.corps[World.corpIndex(corp)];
    switch (job) {
        .begin => |b| {
            if (!guard(w, character, corp)) return 0;
            if (!c.listed) c.* = .{ .esi = c.esi, .count = c.count, .changes = c.changes, .listed = true };
            c.latest += 1;
            b.out.* = .{ .read = c.latest, .corporation_id = corp };
            b.out.after.len = @intCast((std.fmt.bufPrint(&b.out.after.bytes, "{d}", .{c.after}) catch unreachable).len);
            return 1;
        },
        .page => |p| {
            if (!current(w, character, p.head)) return 0;
            for (p.rows) |*row| keep(c, indexOf(corp, &row.id) orelse return 0, row);
            if (p.after) |after| c.after = std.fmt.parseInt(u32, after, 10) catch return 0;
            return 1;
        },
        .restart => |r| {
            if (!current(w, character, r.head)) return 0;
            c.after = 0;
            c.quiet = true;
            w.counts.restarts += 1;
            return 1;
        },
        .due => |d| {
            if (!current(w, character, d.head)) return 0;
            const now = w.wall();
            for (c.kept[0..c.kept_count]) |*k| {
                if (d.out.count == walk_mod.details_max or k.state != .active) continue;
                const near = if (k.ends) |ends| ends > now and ends <= now + soon_s and k.detail_at.? < ends - soon_s else false;
                if (k.detail_at != null and !near) continue;
                d.out.rows[d.out.count] = .{ .number = k.index + 1, .id = uuid(corp, k.index) };
                d.out.count += 1;
            }
            return 1 + d.out.count;
        },
        .detail => |d| {
            if (!current(w, character, d.head)) return 0;
            for (c.kept[0..c.kept_count]) |*k| if (k.index + 1 == d.number) {
                k.ends = d.project.expires;
                k.detail_at = w.wall();
                k.state = d.project.state;
                k.current = d.project.current;
                k.desired = d.project.desired;
                w.counts.details += 1;
            };
            return 1;
        },
        .switch_read => |s| {
            if (!current(w, character, s.head)) return 0;
            c.shown_tick = w.tick;
            c.shown_quiet = c.quiet;
            c.quiet = false;
            return 1;
        },
        .stop => |s| {
            if (s.failure == .too_many) w.counts.too_many += 1;
            return @intFromBool(current(w, character, s.head));
        },
        .refused => return 1,
    }
}

fn current(w: *const World, character: u32, head: store_mod.Head) bool {
    const c = &w.corps[World.corpIndex(head.corporation_id)];
    return guard(w, character, head.corporation_id) and c.listed and c.latest == @as(u64, @intCast(head.read));
}

/// Reads `character`'s corporation's projects through the real walk, to its end, or until
/// the server restarts.
fn read(w: *World, character: u32) Error!void {
    const ch = w.characters[character];
    w.counts.reads += 1;
    w.walk.start(ch.id, ch.user, .background);
    var steps: u32 = 0;
    while (steps < 256 and w.walk.running()) : (steps += 1) {
        if (w.random.uintLessThan(u16, 600) == 0) untick(w, ch.user);
        if (w.random.uintLessThan(u16, 500) == 0) {
            w.counts.abandoned += 1;
            return;
        }
        switch (w.walk.next()) {
            .store => |job| w.walk.onStored(apply(w, character, job)),
            .ask => |ask| {
                if (ask.subject != w.characters[character].corp) return fail(w, "a read of another corporation");
                var response: answer.Response = undefined;
                const got = if (ask.cursor) |cursor| esiPage(w, ask.subject, cursor, &response) else esiDetail(w, ask.subject, ask.project.?, &response);
                if (got) w.walk.onAnswer(&response, w.wall()) else w.walk.onAnswer(error.DeadlinePassed, w.wall());
            },
        }
    }
    if (w.walk.running()) return fail(w, "a read stuck");
    switch (w.walk.result) {
        .switched => w.counts.switched += 1,
        .stopped => w.counts.stopped += 1,
        .gone => w.counts.gone += 1,
        .refused, .store_failed => return fail(w, "a read refused or failed"),
    }
    w.fold(@backingInt(w.walk.result));
}

fn fail(w: *World, what: []const u8) Error {
    assert(what.len > 0);
    std.debug.print("sim project_alerts: tick {d}: {s}\n", .{ w.tick, what });
    return error.InvariantBroken;
}

/// The person unticks Corporation projects: their watches go; a corporation's list goes
/// once nobody left may see it.
fn untick(w: *World, user: u32) void {
    assert(user >= 1 and user <= 3);
    w.ticked[user] = false;
    w.counts.unticks += 1;
    for (w.characters, 0..) |ch, index| if (ch.user == user) {
        w.watches[index] = .{};
    };
    w.user_generations[user] += 1;
    forget(w);
}

fn forget(w: *World) void {
    for (corps, 0..) |corp, at| {
        var seen = false;
        for (w.characters) |ch| seen = seen or (ch.corp == corp and w.ticked[ch.user]);
        if (seen or !w.corps[at].listed) continue;
        w.corps[at] = .{ .esi = w.corps[at].esi, .count = w.corps[at].count, .changes = w.corps[at].changes };
        // Its projects go, and what each watch was told of them with them.
        for (&w.watches) |*watch| watch.told[at] = @splat(0);
        w.corp_generations[at] += 1;
    }
}

fn bit(event: Event) u16 {
    assert(@backingInt(event) < 16);
    return @as(u16, 1) << @intCast(@backingInt(event));
}

/// The events the statement finds true of kept project `k`.
fn eventsOf(w: *const World, k: *const Kept) u16 {
    var bits: u16 = 0;
    const now = w.wall();
    if (k.state == .active) bits |= bit(.project_new);
    if (k.state == .active and k.desired > 0 and k.current < k.desired and k.current * 2 >= k.desired) bits |= bit(.project_half);
    if (k.state == .completed) bits |= bit(.project_completed);
    if ((k.state == .closed or k.state == .expired) and k.current < k.desired) bits |= bit(.project_closed);
    if (k.state == .active) if (k.ends) |ends| {
        if (ends > now and ends <= now + day_s and k.detail_at.? >= ends - soon_s) bits |= bit(.project_ending);
    };
    return bits;
}

/// Judges `character`'s watch against its corporation's last whole read, made at or after
/// `claimed`, as the statement does.
fn judge(w: *World, character: u32, claimed: u32, noted_before: *const [characters_count]?u32) Error!void {
    const ch = w.characters[character];
    if (!w.ticked[ch.user]) return;
    const c = &w.corps[World.corpIndex(ch.corp)];
    const fresh = if (c.shown_tick) |at| at >= claimed else false;
    if (!fresh) return;
    w.counts.judged += 1;
    const watch = &w.watches[character];
    const noting = watch.noted != ch.corp or c.shown_quiet;
    if (noting) w.counts.noted += 1;
    watch.noted = ch.corp;
    const told = &watch.told[World.corpIndex(ch.corp)];
    // A person is told by the first of their characters in the corporation that noted it
    // before this round, as the statement sees it.
    var told_by_other = false;
    for (w.characters[0..character], 0..) |other, index| {
        if (other.user == ch.user and other.corp == ch.corp and noted_before[index] == ch.corp) told_by_other = true;
    }
    for (c.kept[0..c.kept_count]) |*k| {
        const bits = eventsOf(w, k);
        const new = bits & ~told[k.index];
        told[k.index] |= bits;
        if (noting or told_by_other or new == 0) continue;
        for (@backingInt(Event.project_new)..@backingInt(Event.project_ending) + 1) |event| {
            if (new & (@as(u16, 1) << @intCast(event)) == 0) continue;
            try tell(w, character, k, @intCast(event));
        }
    }
}

fn tell(w: *World, character: u32, k: *const Kept, event: u8) Error!void {
    const ch = w.characters[character];
    const at = World.corpIndex(ch.corp);
    const alert: Alert = .{ .user = ch.user, .user_generation = w.user_generations[ch.user], .corp = ch.corp, .corp_generation = w.corp_generations[at], .project = k.index, .event = event };
    for (w.alerts[0..w.alerts_count]) |earlier| if (std.meta.eql(earlier, alert)) return fail(w, "a person told twice");
    if (w.alerts_count == alerts_max) return fail(w, "too many alerts");
    // Never told of a project but its own corporation's, nor of an ending on old details.
    const c = &w.corps[at];
    if (k.index >= c.count) return fail(w, "a project of another corporation");
    if (event == @backingInt(Event.project_ending) and k.detail_at.? < k.ends.? - soon_s) return fail(w, "an ending on old details");
    w.alerts[w.alerts_count] = alert;
    w.alerts_count += 1;
    w.counts.told += 1;
    if (event == @backingInt(Event.project_ending)) w.counts.told_ending += 1;
    w.fold(@as(u64, k.index) *% 31 +% event);
}

fn step(w: *World) Error!void {
    for (&w.corps) |*c| moveCorp(w, c);
    // A seed that has moved nobody by half way moves someone then, so every run covers it.
    const move_due = w.counts.moves == 0 and w.tick == ticks_total / 2;
    if (w.random.uintLessThan(u16, 700) == 0 or move_due) {
        const mover = &w.characters[2];
        mover.corp = if (mover.corp == corps[0]) corps[1] else corps[0];
        w.counts.moves += 1;
        forget(w);
    }
    for (1..4) |user| if (!w.ticked[user] and w.random.uintLessThan(u8, 30) == 0) {
        w.ticked[user] = true;
    };
    // Every 15 minutes one character of each corporation reads it, and every watch there
    // is judged.
    if (w.tick % 15 != 0) return;
    const claimed = w.tick;
    for (corps) |corp| {
        var reader: ?u32 = null;
        for (w.characters, 0..) |ch, index| {
            if (reader == null and ch.corp == corp and w.ticked[ch.user]) reader = @intCast(index);
        }
        if (reader) |index| try read(w, index);
    }
    var noted_before: [characters_count]?u32 = undefined;
    for (&noted_before, w.watches) |*noted, watch| noted.* = watch.noted;
    for (0..characters_count) |character| try judge(w, @intCast(character), claimed, &noted_before);
}

pub fn run(seed: u64) Error!Counts {
    const static = struct {
        var world: World = undefined;
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0x9e_0f_ec_75);
    static.world = .{ .random = prng.random() };
    const w = &static.world;
    while (w.tick < ticks_total) : (w.tick += 1) try step(w);
    const c = w.counts;
    if (c.switched == 0 or c.stopped == 0 or c.gone == 0 or c.moves == 0 or c.unticks == 0 or c.restarts == 0) return error.InvariantBroken;
    if (c.told == 0 or c.told_ending == 0 or c.noted == 0 or c.abandoned == 0 or c.esi_down == 0 or c.too_many == 0) return error.InvariantBroken;
    return c;
}
