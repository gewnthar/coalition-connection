//! Simulation of contract alerts (roadmap core 74): the real reads of contracts lists
//! (src/esi/contracts_walk.zig over src/esi/pages.zig and the real page reader) against
//! a scripted ESI and a model of migration 30's store, and a model of the judging
//! statement (src/alerts/contracts_watch.zig) on what the reads stored.
//!
//! The world: two corporations; four characters of three people, one of them an alt of
//! another's, each watching its own contracts and its corporation's. Contracts come and
//! move through their states; a pilot changes corporation between two reads; ESI goes
//! down, a page fails, the pages change under a read, a list runs past its pages; a person
//! unticks Contracts while a read runs and ticks it again; the server restarts mid-read.
//! The model store makes every check the real statements make: the token's tick, the
//! corporation now, the read number still the latest.
//!
//! Checked every step: no alert is told twice for one watch, contract and event; nobody
//! is told about another corporation's contracts, or about what one of their own
//! characters did; a watch is judged only on a read whole since it was claimed; the first
//! look at a list tells nothing. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const contracts = cc.esi.contracts;
const walk_mod = cc.esi.contracts_walk;
const store_mod = cc.esi.contracts_store;
const answer = cc.esi.answer;
const queue = cc.esi.queue;
const Event = cc.alerts.kinds.Event;
const Contract = contracts.Contract;

pub const Error = error{InvariantBroken};

const ticks_total: u32 = 6_000;
const characters_count: u32 = 4;
const corps = [_]u32{ 98_000_001, 98_000_002 };
/// Contracts one list holds in the model: three pages of four.
const list_rows_max: u32 = 12;
const page_rows: u32 = 4;
const told_max: u32 = 64;
const alerts_max: u32 = 4_096;
const day_s: i64 = 86_400;

pub const Counts = struct {
    trace: u64 = 0xcbf2_9ce4_8422_2325,
    reads: u64 = 0,
    switched: u64 = 0,
    stopped: u64 = 0,
    gone: u64 = 0,
    esi_down: u64 = 0,
    pages_changed: u64 = 0,
    too_many: u64 = 0,
    abandoned: u64 = 0,
    moves: u64 = 0,
    unticks: u64 = 0,
    judged: u64 = 0,
    noted: u64 = 0,
    told: u64 = 0,
    told_own: u64 = 0,
    told_corp: u64 = 0,
};

const Character = struct { id: u32, user: u32, corp: u32 };

/// One list as ESI holds it, and as the store keeps it.
const List = struct {
    rows: [list_rows_max]Contract = undefined,
    count: u32 = 0,
    version: u32 = 1,
    /// The store: read numbers, when the last whole read was, and what it stored.
    latest: u64 = 0,
    shown: u64 = 0,
    shown_tick: ?u32 = null,
    stored: [list_rows_max]Contract = undefined,
    stored_read: [list_rows_max]u64 = @splat(0),
    stored_count: u32 = 0,
};

/// A watch: what it was told of each contract, and the list it last noted.
const Watch = struct {
    on: bool = true,
    noted_owner: ?u32 = null,
    ids: [told_max]u32 = @splat(0),
    told: [told_max]u16 = @splat(0),
    told_count: u32 = 0,
};

const Alert = struct { character: u32, corp: bool, contract: u32, event: u8 };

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
    /// Lists: each character's own, then each corporation's.
    lists: [characters_count + corps.len]List = @splat(.{}),
    watches: [characters_count][2]Watch = @splat(@splat(.{})),
    alerts: [alerts_max]Alert = undefined,
    alerts_count: u32 = 0,
    next_contract: u32 = 1,
    counts: Counts = .{},
    walk: walk_mod.Walk = .{},
    body: [8 * 1024]u8 = undefined,

    fn wall(w: *const World) i64 {
        assert(w.tick <= ticks_total);
        return 1_800_000_000 + @as(i64, w.tick) * 60;
    }

    fn fold(w: *World, value: u64) void {
        w.counts.trace = (w.counts.trace ^ value) *% 0x100_0000_01b3;
        assert(w.counts.trace != 0 or value != 0);
    }

    fn listOf(w: *const World, character: u32, corp: bool) u32 {
        assert(character < characters_count);
        if (!corp) return character;
        const at: u32 = if (w.characters[character].corp == corps[0]) 0 else 1;
        assert(corps[at] == w.characters[character].corp);
        return characters_count + at;
    }

    fn ownerOf(w: *const World, list: u32) u32 {
        assert(list < w.lists.len);
        return if (list < characters_count) w.characters[list].id else corps[list - characters_count];
    }

    fn mine(w: *const World, user: u32, id: u32) bool {
        assert(user >= 1);
        for (w.characters) |c| if (c.user == user and c.id == id) return true;
        return false;
    }
};

/// A contract for `list`: made out to its owner, issued by it, or by a character of the
/// world (an alt among them).
fn addContract(w: *World, list: u32) void {
    const l = &w.lists[list];
    if (l.count == list_rows_max) return;
    const owner = w.ownerOf(list);
    const corp = list >= characters_count;
    const issued = w.random.boolean();
    const someone = w.characters[w.random.uintLessThan(u32, characters_count)].id;
    const now = w.wall();
    l.rows[l.count] = .{
        .contract_id = w.next_contract,
        .issuer_id = if (issued and !corp) owner else if (w.random.boolean()) someone else 2_112_000_001,
        .issuer_corporation_id = if (issued and corp) owner else corps[1],
        .for_corporation = issued and corp,
        .assignee_id = if (issued) 0 else owner,
        .type = if (w.random.boolean()) .courier else .item_exchange,
        .status = .outstanding,
        .availability = .personal,
        .price_cents = 100 * @as(u64, w.random.uintLessThan(u32, 1_000_000)),
        .days_to_complete = 1,
        .issued = now,
        .expires = now + day_s / 2 + w.random.intRangeAtMost(i64, 0, 3 * day_s),
    };
    w.next_contract += 1;
    l.count += 1;
    l.version += 1;
}

/// A contract moves on: accepted (by someone, maybe the owner's alt), finished, rejected
/// or failed; a courier contract the owner took comes too.
fn moveContract(w: *World, list: u32) void {
    const l = &w.lists[list];
    if (l.count == 0) return;
    const row = &l.rows[w.random.uintLessThan(u32, l.count)];
    const someone = if (w.random.boolean()) w.characters[w.random.uintLessThan(u32, characters_count)].id else 2_112_000_009;
    switch (row.status) {
        .outstanding => {
            row.acceptor_id = if (w.random.uintLessThan(u8, 4) == 0) w.ownerOf(list) else someone;
            row.accepted = w.wall();
            row.status = if (row.type == .courier) .in_progress else .finished;
        },
        .in_progress => row.status = switch (w.random.uintLessThan(u8, 3)) {
            0 => .finished,
            1 => .rejected,
            else => .failed,
        },
        else => return,
    }
    l.version += 1;
}

/// ESI's answer to a page of `list`: a scripted failure now and then.
fn esiAnswer(w: *World, list: u32, page: u16, response: *answer.Response) bool {
    const l = &w.lists[list];
    const pages: u32 = @max(1, (l.count + page_rows - 1) / page_rows);
    if (w.random.uintLessThan(u8, 40) == 0) {
        w.counts.esi_down += 1;
        return false;
    }
    var writer: std.Io.Writer = .fixed(&w.body);
    writer.writeByte('[') catch unreachable;
    const from = (page - 1) * page_rows;
    var at = from;
    while (at < @min(l.count, from + page_rows)) : (at += 1) {
        const r = &l.rows[at];
        if (at > from) writer.writeByte(',') catch unreachable;
        writer.print("{{\"contract_id\":{d},\"issuer_id\":{d},\"issuer_corporation_id\":{d},\"for_corporation\":{s},\"assignee_id\":{d}," ++
            "\"acceptor_id\":{d},\"type\":\"{s}\",\"status\":\"{s}\",\"availability\":\"personal\",\"price\":{d},\"days_to_complete\":1," ++
            "\"date_issued\":\"{f}\",\"date_expired\":\"{f}\"", .{
            r.contract_id,             r.issuer_id,      r.issuer_corporation_id, if (r.for_corporation) "true" else "false", r.assignee_id,
            r.acceptor_id,             @tagName(r.type), @tagName(r.status),      r.price_cents / 100,                        Date{ .unix = r.issued },
            Date{ .unix = r.expires },
        }) catch unreachable;
        if (r.accepted) |t| writer.print(",\"date_accepted\":\"{f}\"", .{Date{ .unix = t }}) catch unreachable;
        writer.writeByte('}') catch unreachable;
    }
    writer.writeByte(']') catch unreachable;
    const failing = w.random.uintLessThan(u8, 60) == 0;
    // The list changes under the read now and then: a later page says so.
    const changed = page > 1 and w.random.uintLessThan(u8, 10) == 0;
    if (changed) w.counts.pages_changed += 1;
    const long = w.random.uintLessThan(u16, 80) == 0;
    if (long) w.counts.too_many += 1;
    const pages_text = [_][]const u8{ "1", "2", "3", "4", "5", "6" };
    response.* = .{
        .status = if (failing) 500 else 200,
        .body = writer.buffered(),
        .headers = .{
            .pages = if (long) "6" else pages_text[pages - 1],
            .last_modified = if (changed) "Sat, 26 Dec 2026 11:00:00 GMT" else "Sat, 26 Dec 2026 10:00:00 GMT",
            .expires = "Sat, 26 Dec 2026 10:05:00 GMT",
        },
    };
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

/// The store's guard, as the statements make it: the person's tick, and for a
/// corporation's list the character's corporation now.
fn guard(w: *const World, character: u32, corp: bool, owner: u32) bool {
    const c = w.characters[character];
    assert(owner >= 1);
    if (!w.ticked[c.user]) return false;
    return if (corp) c.corp == owner else c.id == owner;
}

/// Plays one store job as Postgres would; returns its row count.
fn apply(w: *World, character: u32, list: u32, job: walk_mod.Job) u32 {
    const l = &w.lists[list];
    const corp = list >= characters_count;
    switch (job) {
        .begin => |b| {
            if (!guard(w, character, corp, w.ownerOf(list))) return 0;
            l.latest += 1;
            b.out.* = .{ .read = l.latest, .owner_id = w.ownerOf(list) };
            return 1;
        },
        .batch => |b| {
            if (!guard(w, character, corp, b.head.owner_id) or b.head.owner_id != w.ownerOf(list)) return 0;
            if (l.latest != @as(u64, @intCast(b.head.read))) return 0;
            for (b.rows) |*row| {
                var at: u32 = 0;
                while (at < l.stored_count and l.stored[at].contract_id != row.contract_id) : (at += 1) {}
                if (at == l.stored_count) {
                    if (at == list_rows_max) continue;
                    l.stored_count += 1;
                }
                l.stored[at] = row.*;
                l.stored_read[at] = @intCast(b.head.read);
            }
            return 1;
        },
        .switch_read => |s| {
            if (!guard(w, character, corp, s.head.owner_id) or l.latest != @as(u64, @intCast(s.head.read))) return 0;
            l.shown = l.latest;
            l.shown_tick = w.tick;
            return 1;
        },
        .stop => |s| return @intFromBool(guard(w, character, corp, s.head.owner_id) and l.latest == @as(u64, @intCast(s.head.read))),
        .refused => return 1,
    }
}

/// Reads `character`'s list of kind `corp` through the real walk, to its end, or until the
/// server restarts; returns whether the read was made whole.
fn read(w: *World, character: u32, corp: bool) Error!bool {
    const list = w.listOf(character, corp);
    w.counts.reads += 1;
    w.walk.start(w.characters[character].id, w.characters[character].user, corp, .background);
    var steps: u32 = 0;
    while (steps < 64 and w.walk.running()) : (steps += 1) {
        // A person unticks while the read runs, or the server restarts.
        if (w.random.uintLessThan(u16, 400) == 0) untick(w, w.characters[character].user);
        if (w.random.uintLessThan(u16, 300) == 0) {
            w.counts.abandoned += 1;
            return false;
        }
        switch (w.walk.next(w.wall())) {
            .wait => return false,
            .store => |job| w.walk.onStored(apply(w, character, list, job)),
            .ask => |ask| {
                if (ask.subject != w.ownerOf(list)) return fail(w);
                var response: answer.Response = undefined;
                if (esiAnswer(w, list, ask.page, &response)) w.walk.onAnswer(&response, w.wall()) else w.walk.onAnswer(error.DeadlinePassed, w.wall());
            },
        }
    }
    // A read takes a few dozen steps at most: one still running is stuck.
    if (w.walk.running()) return fail(w);
    switch (w.walk.result) {
        .switched => w.counts.switched += 1,
        .stopped => w.counts.stopped += 1,
        .gone => w.counts.gone += 1,
        .refused, .store_failed => return fail(w),
    }
    w.fold(@backingInt(w.walk.result));
    return w.walk.result == .switched;
}

fn fail(w: *World) Error!bool {
    assert(w.tick <= ticks_total);
    std.debug.print("sim contract_alerts: tick {d}: a read went wrong\n", .{w.tick});
    return error.InvariantBroken;
}

/// The person unticks Contracts: their own lists and every watch go (and come back
/// fresh on the next tick); a corporation's list goes once nobody left may see it.
fn untick(w: *World, user: u32) void {
    assert(user >= 1 and user <= 3);
    w.ticked[user] = false;
    w.counts.unticks += 1;
    for (w.characters, 0..) |c, index| {
        if (c.user != user) continue;
        w.lists[index].latest = 0;
        w.lists[index].shown = 0;
        w.lists[index].shown_tick = null;
        w.lists[index].stored_count = 0;
        w.watches[index] = @splat(.{});
    }
    for (corps, 0..) |corp, at| {
        var seen = false;
        for (w.characters) |c| seen = seen or (c.corp == corp and w.ticked[c.user]);
        if (!seen) w.lists[characters_count + at].stored_count = 0;
    }
}

/// The events the judge's statement finds true of stored contract `ct` for a watch of
/// `character` on the list of `owner`, as bits.
fn eventsOf(w: *const World, character: u32, corp: bool, owner: u32, ct: *const Contract) u16 {
    const c = w.characters[character];
    const issued = if (corp) ct.issuer_corporation_id == owner and ct.for_corporation else ct.issuer_id == c.id and !ct.for_corporation;
    const to_me = ct.assignee_id == owner;
    const by_mine = w.mine(c.user, ct.acceptor_id);
    var bits: u16 = 0;
    const bit = struct {
        fn of(event: Event) u16 {
            return @as(u16, 1) << @intCast(@backingInt(event));
        }
    }.of;
    if (to_me and ct.status == .outstanding and !w.mine(c.user, ct.issuer_id)) bits |= bit(.new);
    if (issued and !by_mine) switch (ct.status) {
        .in_progress => bits |= bit(.accepted),
        .finished, .finished_issuer, .finished_contractor => bits |= bit(.finished),
        .rejected => bits |= bit(.rejected),
        .failed => bits |= bit(.failed),
        else => {},
    };
    const now = w.wall();
    if ((issued or to_me) and ct.status == .outstanding and ct.expires > now and ct.expires <= now + day_s) bits |= bit(.expiring);
    if (ct.type == .courier and ct.status == .in_progress and ct.acceptor_id == owner) {
        const due = (ct.accepted orelse 0) + day_s * ct.days_to_complete;
        if (due > now and due <= now + day_s) bits |= bit(.courier_due);
    }
    return bits;
}

/// Judges `character`'s watch of kind `corp` against its list's last whole read, made
/// at or after `claimed`, as the statement does; checks every rule it keeps.
fn judge(w: *World, character: u32, corp: bool, claimed: u32) Error!void {
    const c = w.characters[character];
    if (!w.ticked[c.user]) return;
    const list = w.listOf(character, corp);
    const l = &w.lists[list];
    const owner = w.ownerOf(list);
    const fresh = if (l.shown_tick) |at| at >= claimed else false;
    if (!fresh) return;
    w.counts.judged += 1;
    const watch = &w.watches[character][@intFromBool(corp)];
    const noting = watch.noted_owner != owner;
    if (noting) {
        watch.* = .{ .noted_owner = owner };
        w.counts.noted += 1;
    }
    for (l.stored[0..l.stored_count], l.stored_read[0..l.stored_count]) |*ct, at_read| {
        // A contract a later read stored again, before it failed, still stands as read.
        if (at_read < l.shown) continue;
        const bits = eventsOf(w, character, corp, owner, ct);
        var at: u32 = 0;
        while (at < watch.told_count and watch.ids[at] != ct.contract_id) : (at += 1) {}
        if (at == watch.told_count) {
            if (at == told_max) continue;
            watch.ids[at] = ct.contract_id;
            watch.told[at] = 0;
            watch.told_count += 1;
        }
        const new = bits & ~watch.told[at];
        watch.told[at] |= bits;
        if (noting or new == 0) continue;
        for (@backingInt(Event.new)..@backingInt(Event.courier_due) + 1) |event| {
            if (new & (@as(u16, 1) << @intCast(event)) == 0) continue;
            try tell(w, .{ .character = character, .corp = corp, .contract = ct.contract_id, .event = @intCast(event) }, owner, ct);
        }
    }
}

fn tell(w: *World, alert: Alert, owner: u32, ct: *const Contract) Error!void {
    const c = w.characters[alert.character];
    // Never told twice; never about another corporation's list; never what one's own
    // character did.
    for (w.alerts[0..w.alerts_count]) |earlier| if (std.meta.eql(earlier, alert)) {
        std.debug.print("sim contract_alerts: tick {d}: {d} told twice of contract {d}, event {d}, corp {}\n", .{ w.tick, c.id, alert.contract, alert.event, alert.corp });
        return error.InvariantBroken;
    };
    if (alert.corp and owner != c.corp) return error.InvariantBroken;
    if (!alert.corp and owner != c.id) return error.InvariantBroken;
    if (alert.event == @backingInt(Event.new) and w.mine(c.user, ct.issuer_id)) return error.InvariantBroken;
    if (w.alerts_count == alerts_max) return error.InvariantBroken;
    w.alerts[w.alerts_count] = alert;
    w.alerts_count += 1;
    w.counts.told += 1;
    if (alert.corp) w.counts.told_corp += 1 else w.counts.told_own += 1;
    w.fold(ct.contract_id *% 31 +% alert.event);
}

fn step(w: *World) Error!void {
    // The world moves: contracts come and change, a pilot changes corporation, a person
    // ticks Contracts again.
    for (0..w.lists.len) |list| {
        if (w.random.uintLessThan(u8, 20) == 0) addContract(w, @intCast(list));
        if (w.random.uintLessThan(u8, 15) == 0) moveContract(w, @intCast(list));
    }
    // A seed that has moved nobody by half way moves someone then, so every run covers it.
    const move_due = w.counts.moves == 0 and w.tick == ticks_total / 2;
    if (w.random.uintLessThan(u16, 700) == 0 or move_due) {
        const mover = &w.characters[2];
        mover.corp = if (mover.corp == corps[0]) corps[1] else corps[0];
        w.counts.moves += 1;
    }
    for (1..4) |user| if (!w.ticked[user] and w.random.uintLessThan(u8, 30) == 0) {
        w.ticked[user] = true;
    };
    // Every 15 minutes each watch is claimed, its list read, and judged.
    if (w.tick % 15 != 0) return;
    for (0..characters_count) |character| {
        for ([_]bool{ false, true }) |corp| {
            if (!w.ticked[w.characters[character].user]) continue;
            const claimed = w.tick;
            _ = try read(w, @intCast(character), corp);
            try judge(w, @intCast(character), corp, claimed);
        }
    }
}

pub fn run(seed: u64) Error!Counts {
    const static = struct {
        var world: World = undefined;
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0xc0_47_ac_75);
    static.world = .{ .random = prng.random() };
    const w = &static.world;
    while (w.tick < ticks_total) : (w.tick += 1) try step(w);
    const c = w.counts;
    if (c.switched == 0 or c.stopped == 0 or c.gone == 0 or c.moves == 0 or c.unticks == 0) return error.InvariantBroken;
    if (c.told_own == 0 or c.told_corp == 0 or c.noted == 0 or c.abandoned == 0 or c.esi_down == 0) return error.InvariantBroken;
    return c;
}
