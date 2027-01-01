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
//! Beside them runs the real daily sweep of last times in game
//! (src/esi/online_sweep.zig), whose claims the model answers by the rules of
//! src/esi/online.zig: a due row for each character with a token whose person ticked
//! Last time in game, added and deleted as the triggers do, and moved a day on when
//! claimed. Pilots tick and untick that feature too, also while a sweep's job runs.
//!
//! The run alternates storms and calms. In a storm ESI answers 503s and loses answers, SSO
//! fails refreshes, Postgres fails jobs, and the process restarts now and then (jobs, the
//! queue and the refresher start over; a store job out may or may not have been
//! committed). A calm has none of these, and no pilot changes anything.
//!
//! Inventory runs as one more part of a pilot's job (src/esi/inventory_walk.zig): ESI's
//! assets and blueprints each have a version that changes now and then in a storm, with
//! one to three pages (an asset version now and then has 101, too many), and a names
//! answer for the items asked about; in a storm a page now and then can't be read. The model keeps every stored row under its read
//! number, as migration 22 does, and the triggers delete them all when the character, its
//! token or its tick of Inventory goes, also while a read runs. Each page also holds an item
//! in a player structure, so a switch asks for the names of up to three structures
//! (src/esi/structures_store.zig): ESI refuses a character a third of them with a 403, by
//! a rule the model knows, and in a storm answers 503s, loses answers and now and then
//! says the error limit is used up (420). The model keeps each answer for its character
//! alone, as migration 26 does, and forgets them with its items.
//!
//! Planets run as one more part (src/esi/planets_walk.zig): ESI's list of colonies has a
//! version that changes now and then in a storm, with one or two colonies, and the second
//! one's layout answers 404 in every third version: it went between the list and its
//! layout. The model keeps each stored colony under its read number, as migration 29 does,
//! and the triggers delete them all when the character, its token or its tick of Planets
//! goes, also while a read runs.
//!
//! Checked as the run goes:
//!   - every request is for a part its job's plan found ticked, granted and due, under
//!     that character's own access token; a sweep's job asks only for last time in game,
//!     a pilot's never;
//!   - nothing is asked for before its Expires and its gap, and never once refused;
//!   - no ETag outlives its rows, and nothing is stored for a character without its token
//!     and its tick;
//!   - in a calm, a read asked for every character reads every part that was wanted and
//!     due at the calm's start, within a bound;
//!   - in a calm, a character the sweep claimed while its last time in game was wanted
//!     and due has it read by the calm's end, also when a pilot's job held it as the claim
//!     came back (two people tick the feature as each calm starts, since a character read
//!     once is not due again for 20 hours);
//!   - the jobs' and the queue's own counts agree every tick;
//!   - a read is switched to only when it holds every page of one version of the assets
//!     and of the blueprints: nobody is ever shown half a set, or a mix of two; the shown
//!     read stays whole, and no inventory row outlives the token or the tick;
//!   - the page's rows, made at the switch, belong to the shown read alone, each walked up
//!     to the station or structure its item is finally in;
//!   - a planets read is switched to only when it holds every colony of the list ESI last
//!     gave that character but those whose layout answered 404, and nothing else; no
//!     colony outlives the token or the tick;
//!   - a structure is asked about only with its character's own token, and only when the
//!     model's own list of what is wanted holds it: one of the read's structures, not
//!     answered lately for that character, and named for none of its person's other
//!     characters; a name is kept only from an answer to that character, a refusal only
//!     from a 403, and neither outlives the token or the tick.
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
const walk = esi.inventory_walk;
const colonies_walk = esi.planets_walk;
const scopes = cc.sso.scopes;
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
/// The scopes a grant here may hold: every one but the contracts lists', the projects',
/// the industry jobs', the mercenary dens' and the fleet's, whose parts are never due here.
const all_scopes: u16 = @intCast(scopes.known & ~(parts.Part.contracts.scope() | parts.Part.corp_contracts.scope() |
    parts.Part.corp_projects.scope() | parts.Part.industry_jobs.scope() | parts.Part.dens.scope() | parts.Part.fleet.scope()));
/// Last time in game's index among the parts.
const online_part: u32 = @backingInt(parts.Part.online);
const attributes_part: u32 = @backingInt(parts.Part.attributes);
/// Inventory's index among the parts: the last.
const inventory_part: u32 = @backingInt(parts.Part.inventory);
/// Planets' index among the parts: before inventory.
const planets_part: u32 = @backingInt(parts.Part.planets);
/// The contracts lists' indexes: read by the contract alerts' sweep alone, which
/// sim/contract_alerts.zig drives; never due here.
const contracts_part: u32 = @backingInt(parts.Part.contracts);
const corp_contracts_part: u32 = @backingInt(parts.Part.corp_contracts);
/// The projects' index: read by the project alerts' sweep alone (sim/project_alerts.zig).
const corp_projects_part: u32 = @backingInt(parts.Part.corp_projects);
/// The industry jobs' index: read by the pilot's job and the industry job alerts' sweep
/// (sim/industry_alerts.zig); nobody here ticks Industry jobs, so never due here.
const industry_part: u32 = @backingInt(parts.Part.industry_jobs);
/// The planets the model's colonies are on: this plus 1, and plus 2 in an even version.
const planet_base: u32 = 40_000_000;
/// Colony rows one character's model keeps at most: two reads of two colonies, with room.
const colony_rows_max: u32 = 8;
/// Rows of every read one character's model keeps at most: two reads of at most three
/// pages of three items, two blueprints, three names and nine page rows, with room.
const inventory_rows_max: u32 = 56;
/// The structure the items of a page `n` are in is this plus `n`.
const structure_base: u64 = 1_035_466_617_940;
/// Structures one character's model keeps answers for: one a page, three pages at most.
const structures_kept_max: u32 = 4;
const station_id: u64 = 60003760;
/// A calm's claims are checked this long after it began. Reason: the pilots' reads end
/// within `calm_check_ticks`, then a claim a minute takes up to four characters.
const calm_online_ticks: u32 = calm_ticks - calm_settle_ticks - 1;

comptime {
    assert(calm_settle_ticks + calm_check_ticks < calm_ticks);
    assert(calm_settle_ticks > lost_ticks + 10 * (reply_ticks_max + store_ticks_max + 2));
    assert(id_base + characters_max <= parts.id_max);
    assert(characters_max % users_max == 0);
    assert(online_part == parts_count - 8 and planets_part == parts_count - 2 and inventory_part == parts_count - 1);
    assert(industry_part == online_part + 1 and contracts_part == online_part + 2);
    assert(corp_contracts_part == online_part + 3 and corp_projects_part == online_part + 4);
    assert(@backingInt(parts.Part.dens) == online_part + 5);
    // The fleet's is the one scope past 16 bits, and no grant here holds it.
    assert(scopes.known & ~@as(scopes.Mask, std.math.maxInt(u16)) == parts.Part.fleet.scope());
    assert(calm_check_ticks < calm_online_ticks);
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
    online_unticks: u64 = 0,
    claims: u64 = 0,
    claimed: u64 = 0,
    /// Of those, characters a pilot's job held as the claim came back.
    claimed_held: u64 = 0,
    online_stored: u64 = 0,
    online_checked: u64 = 0,
    inventory_switched: u64 = 0,
    inventory_stopped: u64 = 0,
    planets_switched: u64 = 0,
    planets_stopped: u64 = 0,
    planets_gone: u64 = 0,
    planets_unticks: u64 = 0,
    inventory_names: u64 = 0,
    inventory_unticks: u64 = 0,
    structures_asked: u64 = 0,
    structures_named: u64 = 0,
    structures_refused: u64 = 0,
    error_limited: u64 = 0,
    trace: u64 = fnv_offset,
};

const Row = struct { read_at: i64, expires_at: i64, refused: bool, etag: u32 };

/// A row is migration 23's page row, made by the switch for each item of the read switched
/// to, with the place the item is finally in.
const StoredKind = enum(u8) { item, blueprint, name, row };
/// One stored row of an inventory read. An item's ID says its version and page:
/// version * 10,000 + page * 10 + k for items (k 0, an unpacked ship in a station; 1, in
/// that ship; 2, in a structure), and version * 10,000 + 5,000 + page for blueprints. An
/// item's `location` is where it is; a row's is its place.
const Stored = struct { read: u32, kind: StoredKind, item_id: u64, location: u64 = 0 };

/// Migration 26's answer about one structure for one character.
const Kept = struct { id: u64, named: bool, asked_at: i64 };

/// What migration 22 keeps for one character.
const Inventory = struct {
    shown: u32 = 0,
    latest: u32 = 0,
    len: u32 = 0,
    rows: [inventory_rows_max]Stored = undefined,
    structures_len: u32 = 0,
    structures: [structures_kept_max]Kept = undefined,

    /// Deletes the rows of every read but `keep`.
    fn dropOthers(inv: *Inventory, keep: u32) void {
        var kept: u32 = 0;
        for (inv.rows[0..inv.len]) |row| {
            if (row.read != keep) continue;
            inv.rows[kept] = row;
            kept += 1;
        }
        assert(kept <= inv.len);
        inv.len = kept;
    }

    /// The switch to `read` makes a page row for each item of the read, walked up through
    /// the items that hold it to the place it is finally in, as migration 23's statement
    /// does, at most `place_steps_max` steps.
    fn addRows(inv: *Inventory, read: u32) void {
        assert(read >= 1 and read == inv.shown);
        const len = inv.len;
        for (0..len) |at| {
            const row = inv.rows[at];
            if (row.read != read or row.kind != .item) continue;
            if (inv.len == inv.rows.len) break;
            var place = row.location;
            var steps: u32 = 0;
            while (steps < esi.inventory_store.place_steps_max) : (steps += 1) {
                place = inv.locationOf(read, place) orelse break;
            }
            inv.rows[inv.len] = .{ .read = read, .kind = .row, .item_id = row.item_id, .location = place };
            inv.len += 1;
        }
        assert(inv.len >= len);
    }

    /// Where item `item_id` of `read` is, or null for an ID that is no item of it.
    fn locationOf(inv: *const Inventory, read: u32, item_id: u64) ?u64 {
        for (inv.rows[0..inv.len]) |row| {
            if (row.read == read and row.kind == .item and row.item_id == item_id) return row.location;
        }
        return null;
    }

    fn keptOf(inv: *Inventory, id: u64) ?*Kept {
        for (inv.structures[0..inv.structures_len]) |*k| {
            if (k.id == id) return k;
        }
        return null;
    }

    fn has(inv: *const Inventory, read: u32, kind: StoredKind, item_id: u64) bool {
        for (inv.rows[0..inv.len]) |row| {
            if (row.read == read and row.kind == kind and row.item_id == item_id) return true;
        }
        return false;
    }
};

/// Pages one version of the assets has: now and then 101, too many.
fn assetPages(version: u32) u32 {
    assert(version >= 1);
    return if (version % 7 == 3) 101 else 1 + version % 3;
}

fn blueprintPages(version: u32) u32 {
    assert(version >= 1);
    return 1 + version % 2;
}
/// A planets read's stored colonies, by read number, as migration 29 keeps them.
const Colonies = struct {
    latest: u32 = 0,
    shown: u32 = 0,
    len: u32 = 0,
    rows: [colony_rows_max]struct { read: u32, planet: u32 } = undefined,

    fn dropOthers(colonies: *Colonies, keep: u32) void {
        var kept: u32 = 0;
        for (colonies.rows[0..colonies.len]) |row| {
            if (row.read != keep) continue;
            colonies.rows[kept] = row;
            kept += 1;
        }
        colonies.len = kept;
    }

    /// The planets of `read`, as bits above `planet_base`.
    fn planetsOf(colonies: *const Colonies, read: u32) u8 {
        var bits: u8 = 0;
        for (colonies.rows[0..colonies.len]) |row| {
            if (row.read == read) bits |= @as(u8, 1) << @intCast(row.planet - planet_base);
        }
        return bits;
    }
};

/// The planets ESI lists in `version`, as bits above `planet_base`.
fn listedIn(version: u32) u8 {
    return if (version % 2 == 0) 0b110 else 0b10;
}

const Character = struct {
    linked: bool = true,
    token: bool = false,
    scopes: u16 = 0,
    stamp: i64 = 0,
    revoked: bool = false,
    rows: [parts_count]?Row = @splat(null),
    data: [parts_count]bool = @splat(false),
    /// ESI's current version of each part; its ETag is "v<version>". Inventory's is the
    /// assets'.
    version: [parts_count]u32 = @splat(1),
    blueprint_version: u32 = 1,
    inventory: Inventory = .{},
    colonies: Colonies = .{},
    /// The planets ESI's last list gave, and those whose layout answered 404 since.
    listed: u8 = 0,
    gone: u8 = 0,
    /// The structures the last `structures` statement gave: the only ones it may ask about.
    wanted_len: u32 = 0,
    wanted: [walk.structures_max]u64 = undefined,
};

/// Whether ESI lets character `id` dock at structure `structure`: the model's rule.
fn docks(id: u32, structure: u64) bool {
    return (id + structure) % 3 != 0;
}

/// What a job's plan found, kept by slot for the checks.
const Snapshot = struct { character: u32 = 0, due: u16 = 0, live: bool = false };

/// Who started a character's job: a pilot's request or the sweep.
const Kind = enum(u8) { pilot, sweep };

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

/// Plays the claim's store: the same calls as src/esi/online_sweep.zig's `Store`.
const OnlineStore = struct {
    pub const sweep_spec = esi.online_sweep.online_spec;
    world: *World,
    out: ?*[esi.online_sweep.claim_max]esi.online.Claimed = null,
    limit: u8 = 0,
    ready: u32 = 0,

    pub fn submit(s: *OnlineStore, out: *[esi.online_sweep.claim_max]esi.online.Claimed, limit: u8, now: u64) error{Busy}!void {
        assert(now == s.world.now());
        assert(limit >= 1 and limit <= esi.online_sweep.claim_max);
        if (s.out != null) return error.Busy;
        if (s.world.phase == .storm and s.world.chance(5)) return error.Busy;
        s.* = .{ .world = s.world, .out = out, .limit = limit, .ready = s.world.tick + 1 + s.world.draw(store_ticks_max) };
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
    /// Each person's tick of Last time in game.
    ticked_online: [users_max]bool,
    /// Each person's tick of Inventory.
    ticked_inventory: [users_max]bool,
    /// Each person's tick of Planets.
    ticked_planets: [users_max]bool,
    /// Each character's character_online row: when it is due, or null with none.
    due_at: [characters_max]?i64,
    /// Whether each character's last time in game was wanted and due when the sweep claimed
    /// it in a calm, and when that was.
    claim_due: [characters_max]bool,
    claimed_at: [characters_max]?i64,
    /// Each character's last plan: one job a character runs at a time.
    snapshots: [characters_max]Snapshot,
    /// What was wanted and due for each character at a calm's start.
    calm_due: [characters_max]u16,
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

    /// What the triggers delete when the character or its token goes: every row read for
    /// it, and its due row.
    fn forget(w: *World, index: u32) void {
        const c = &w.characters[index];
        c.rows = @splat(null);
        c.data = @splat(false);
        c.inventory = .{};
        c.colonies = .{};
        w.due_at[index] = null;
    }

    /// What an untick of `feature` deletes: My characters' rows, last time in game and its
    /// due row, or everything read for Inventory.
    fn forgetFeature(w: *World, index: u32, feature: u6) void {
        const c = &w.characters[index];
        for (parts.all, 0..) |part, p| {
            if (part.feature() != feature) continue;
            c.rows[p] = null;
            c.data[p] = false;
        }
        if (feature == parts.Part.online.feature()) w.due_at[index] = null;
        if (feature == parts.Part.inventory.feature()) c.inventory = .{};
        if (feature == parts.Part.planets.feature()) c.colonies = .{};
    }

    fn tickedFor(w: *const World, index: u32, p: usize) bool {
        const user = userOf(index) - 1;
        if (p == inventory_part) return w.ticked_inventory[user];
        if (p == planets_part) return w.ticked_planets[user];
        return if (p == online_part) w.ticked_online[user] else w.ticked[user];
    }

    /// The store's guard for part `p`: the token, and the tick of the part's feature.
    fn guard(w: *const World, index: u32, p: usize) bool {
        const c = &w.characters[index];
        return c.linked and c.token and w.tickedFor(index, p);
    }

    /// Parts wanted and due at `wall` for a job of `kind`, by the rules, worked out here
    /// on their own.
    fn wantedDue(w: *const World, index: u32, at: i64, kind: Kind) u16 {
        const c = &w.characters[index];
        if (!c.linked or !c.token) return 0;
        var due: u16 = 0;
        for (0..parts_count) |p| {
            if (p == contracts_part or p == corp_contracts_part or p == corp_projects_part or p == industry_part or p == @backingInt(parts.Part.dens)) continue;
            if (p == @backingInt(parts.Part.fleet)) continue;
            if ((p == online_part) != (kind == .sweep) or !w.tickedFor(index, p)) continue;
            if (!grants(c.scopes, p)) continue;
            const gap: i64 = if (p == inventory_part or p == planets_part) 3_600 else if (p == online_part) cc.constants.character_online_gap_s else if (p == 2 or p == 3) 60 else 300;
            const ok = if (c.rows[p]) |row| !row.refused and at >= row.expires_at and at >= row.read_at + gap else true;
            if (ok) due |= @as(u16, 1) << @intCast(p);
        }
        return due;
    }

    /// A request reached ESI: checked against its character's last plan.
    fn onAsked(w: *World, bytes: []const u8) void {
        w.counts.asked += 1;
        if (std.mem.startsWith(u8, bytes, "GET /universe/structures/")) return w.onStructureAsked(bytes);
        const id = std.fmt.parseInt(u32, between(bytes, "/characters/", "/"), 10) catch unreachable;
        const part = partOf(bytes);
        const index = id - id_base;
        const snapshot = w.snapshots[index];
        if (!snapshot.live) return w.fail("{d} asked with no plan", .{id});
        if (snapshot.due & (@as(u16, 1) << @intCast(part)) == 0) w.fail("{d} part {d} asked, not wanted and due at plan", .{ id, part });
        var expected: [32]u8 = undefined;
        const token = std.fmt.bufPrint(&expected, "Bearer tok{d}\r\n", .{id}) catch unreachable;
        if (std.mem.find(u8, bytes, token) == null) w.fail("{d} asked without its own token", .{id});
        w.fold(id *% 31 +% part);
    }

    /// A structure asked about: with a live plan's own token, and only one the last
    /// `structures` statement gave that character.
    fn onStructureAsked(w: *World, bytes: []const u8) void {
        const id = std.fmt.parseInt(u32, between(bytes, "Bearer tok", "\r\n"), 10) catch unreachable;
        const structure = std.fmt.parseInt(u64, between(bytes, "/universe/structures/", " "), 10) catch unreachable;
        const index = id - id_base;
        assert(index < characters_max);
        assert(structure > structure_base);
        w.counts.structures_asked += 1;
        if (!w.snapshots[index].live) return w.fail("{d} asked about a structure with no plan", .{id});
        if (w.snapshots[index].due & (@as(u16, 1) << @intCast(inventory_part)) == 0) w.fail("{d} asked about a structure without an inventory read", .{id});
        const c = &w.characters[index];
        if (std.mem.findScalar(u64, c.wanted[0..c.wanted_len], structure) == null) w.fail("{d} asked about structure {d}, not wanted", .{ id, structure });
        w.fold(structure *% 7 +% id);
    }

    /// A read switched to, or shown, must hold every page of one version of the assets and
    /// of the blueprints, and nothing else.
    fn checkWhole(w: *World, index: u32, read: u32) void {
        const inv = &w.characters[index].inventory;
        assert(read >= 1 and read <= inv.latest);
        var counts: [2]u32 = .{ 0, 0 };
        var versions: [2]u64 = .{ 0, 0 };
        var mixed = false;
        for (inv.rows[0..inv.len]) |row| {
            if (row.read != read or row.kind == .name or row.kind == .row) continue;
            const at: u32 = @backingInt(row.kind);
            const version = row.item_id / 10_000;
            if (versions[at] == 0) versions[at] = version;
            mixed = mixed or versions[at] != version;
            counts[at] += 1;
        }
        const whole = !mixed and versions[0] >= 1 and versions[1] >= 1 and
            counts[0] == 3 * assetPages(@intCast(versions[0])) and counts[1] == blueprintPages(@intCast(versions[1]));
        if (!whole) w.fail("{d}: read {d} shown with half a set or a mix of two", .{ id_base + index, read });
    }

    fn checkRows(w: *World) void {
        for (&w.characters, 0..) |*c, index| {
            for (0..parts_count) |p| {
                const row = c.rows[p] orelse continue;
                if (row.etag != 0 and !c.data[p]) w.fail("{d} part {d}: an ETag without rows", .{ id_base + index, p });
                if (c.data[p] and !w.guard(@intCast(index), p)) w.fail("{d} part {d}: rows without token or tick", .{ id_base + index, p });
                if (c.data[p] and !grants(c.scopes, p)) w.fail("{d} part {d}: rows its token doesn't grant", .{ id_base + index, p });
            }
            const inv = &c.inventory;
            if (inv.latest > 0 and !w.guard(@intCast(index), inventory_part)) w.fail("{d}: inventory rows without token or tick", .{id_base + index});
            if (inv.shown > 0) w.checkWhole(@intCast(index), inv.shown);
            // Page rows belong only to the shown read, each at its item's final place.
            for (inv.rows[0..inv.len]) |row| {
                if (row.kind != .row) continue;
                if (row.read != inv.shown or !inv.has(row.read, .item, row.item_id)) w.fail("{d}: a page row of another read than its items", .{id_base + index});
                const page = (row.item_id % 10_000) / 10;
                const place = if (row.item_id % 10 == 2) structure_base + page else station_id;
                if (row.location != place) w.fail("{d}: item {d} placed at {d}", .{ id_base + index, row.item_id, row.location });
            }
            // Structures' answers: only with the token and the tick, a name only where the
            // character may dock.
            if (inv.structures_len > 0 and !w.guard(@intCast(index), inventory_part)) w.fail("{d}: structures kept without token or tick", .{id_base + index});
            for (inv.structures[0..inv.structures_len]) |k| {
                if (k.named != docks(id_base + @as(u32, @intCast(index)), k.id)) w.fail("{d}: structure {d} kept against ESI's answer", .{ id_base + index, k.id });
            }
            if (c.colonies.latest > 0 and !w.guard(@intCast(index), planets_part)) w.fail("{d}: colonies without token or tick", .{id_base + index});
            // A due row only while the token and the tick are there.
            if (w.due_at[index] != null and !w.guard(@intCast(index), online_part)) w.fail("{d}: a due row without token or tick", .{id_base + index});
        }
    }
};

/// Whether a token holding `held` grants every scope part `p` needs.
fn grants(held: u16, p: usize) bool {
    const need = parts.all[p].scope();
    assert(need != 0);
    return held & need == need;
}

fn between(bytes: []const u8, before: []const u8, after: []const u8) []const u8 {
    const from = std.mem.find(u8, bytes, before).? + before.len;
    const to = std.mem.findPos(u8, bytes, from, after).?;
    return bytes[from..to];
}

fn partOf(bytes: []const u8) u32 {
    const head = bytes[0..std.mem.find(u8, bytes, " HTTP/1.1").?];
    if (std.mem.find(u8, head, "/assets") != null or std.mem.find(u8, head, "/blueprints") != null) return inventory_part;
    if (std.mem.find(u8, head, "/planets") != null) return planets_part;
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
    online_store: OnlineStore,
    sweep: esi.online_sweep.Sweep(OnlineStore, reads.Reads(Store, Refresher, queue.Queue(Pool))),
};

fn start(wl: *Workload) void {
    wl.pool = .{ .world = &wl.world };
    wl.refresher = .{ .world = &wl.world };
    wl.store = .{ .world = &wl.world };
    wl.q.init(&wl.pool, &wl.buffers);
    for (parts.all) |part| wl.q.limits.assumeNoBucket(part.routeOf());
    wl.q.limits.assumeNoBucket(.blueprints);
    wl.q.limits.assumeNoBucket(.asset_names);
    wl.q.limits.assumeNoBucket(.structure);
    wl.jobs.init(&wl.store, &wl.refresher, &wl.q);
    wl.online_store = .{ .world = &wl.world };
    wl.sweep.init(&wl.online_store, &wl.jobs, wl.world.now());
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
    // A claim out may or may not have been committed: either way its rows moved a day on.
    if (wl.online_store.out != null and w.chance(50)) _ = claim(w, wl.online_store.out.?, wl.online_store.limit);
    start(wl);
    w.fold(0x5e57);
}

fn bodyOf(part: u32, version: u32, out: []u8) []const u8 {
    return switch (part) {
        0 => std.fmt.bufPrint(out, "{{\"skills\":[{{\"skill_id\":3300,\"trained_skill_level\":{d},\"active_skill_level\":1,\"skillpoints_in_skill\":{d}}}],\"total_sp\":{d}}}", .{ version % 6, version, version }),
        1 => std.fmt.bufPrint(out, "[{{\"queue_position\":0,\"skill_id\":3300,\"finished_level\":{d},\"start_date\":\"2026-12-24T03:57:00Z\",\"finish_date\":\"2027-01-0{d}T00:00:00Z\"}},{{\"queue_position\":1,\"skill_id\":3301,\"finished_level\":1}}]", .{ version % 6, 1 + version % 9 }),
        2 => std.fmt.bufPrint(out, "{{\"solar_system_id\":{d}}}", .{30000000 + version}),
        3 => std.fmt.bufPrint(out, "{{\"ship_type_id\":{d},\"ship_name\":\"S{d}\"}}", .{ 600 + version, version }),
        attributes_part => std.fmt.bufPrint(out, "{{\"charisma\":{d},\"intelligence\":27,\"memory\":21,\"perception\":20,\"willpower\":19,\"bonus_remaps\":1}}", .{1 + version % 40}),
        online_part => std.fmt.bufPrint(out, "{{\"online\":{s},\"last_logout\":\"2026-12-2{d}T12:30:00Z\"}}", .{ if (version % 2 == 0) "true" else "false", version % 10 }),
        else => std.fmt.bufPrint(out, "{d}.{d:0>2}", .{ version, version % 100 }),
    } catch unreachable;
}

/// ESI's answer to an inventory request: a page of assets or blueprints of the current
/// version, with its count and Last-Modified, or names for the items asked about.
fn inventoryReply(w: *World, index: u32, bytes: []const u8, out: []u8) u32 {
    const c = &w.characters[index];
    var date: [29]u8 = undefined;
    httpDate(w.wall() + w.draw(400), &date);
    if (w.chance(3)) {
        w.counts.answered_403 += 1;
        return @intCast((std.fmt.bufPrint(out, "HTTP/1.1 403 Forbidden\r\nContent-Length: 2\r\n\r\n{{}}", .{}) catch unreachable).len);
    }
    w.counts.answered_200 += 1;
    var body: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&body);
    var head_extra: [96]u8 = undefined;
    var extra: []const u8 = "";
    if (std.mem.find(u8, bytes, "/assets/names") != null) {
        const list = between(bytes, "\r\n\r\n[", "]");
        var ids = std.mem.splitScalar(u8, list, ',');
        writer.writeByte('[') catch unreachable;
        var first = true;
        while (ids.next()) |id| : (first = false) writer.print("{s}{{\"item_id\":{s},\"name\":\"N{s}\"}}", .{ if (first) "" else ",", id, id }) catch unreachable;
        writer.writeByte(']') catch unreachable;
    } else {
        const assets = std.mem.find(u8, bytes, "/assets?") != null;
        const version = if (assets) c.version[inventory_part] else c.blueprint_version;
        const pages = if (assets) assetPages(version) else blueprintPages(version);
        const page = std.fmt.parseInt(u32, between(bytes, "?page=", " "), 10) catch unreachable;
        var modified: [29]u8 = undefined;
        httpDate(wall_base - 100_000 + version, &modified);
        extra = std.fmt.bufPrint(&head_extra, "X-Pages: {d}\r\nLast-Modified: {s}\r\n", .{ pages, &modified }) catch unreachable;
        const base: u64 = @as(u64, version) * 10_000;
        writer.writeByte('[') catch unreachable;
        // Now and then in a storm, a page that can't be read: the read stops, noted.
        if (w.phase == .storm and w.chance(3)) writer.writeAll("{\"item_id\":0}") catch unreachable;
        if (page <= pages and assets) {
            // The page's unpacked ship, in a station's hangar, holds its second item; its
            // third is in a structure's hangar.
            for (0..3) |k| writer.print("{s}{{\"item_id\":{d},\"location_flag\":\"{s}\",\"location_id\":{d},\"is_singleton\":{},\"quantity\":1,\"type_id\":587}}", .{
                if (k == 0) "" else ",",
                base + page * 10 + k,
                if (k == 1) "Cargo" else "Hangar",
                switch (k) {
                    0 => station_id,
                    1 => base + page * 10,
                    else => structure_base + page,
                },
                k == 0,
            }) catch unreachable;
        } else if (page <= pages) {
            writer.print("{{\"item_id\":{d},\"location_flag\":\"Hangar\",\"location_id\":60003760,\"runs\":-1,\"material_efficiency\":10,\"time_efficiency\":20,\"type_id\":691}}", .{base + 5_000 + page}) catch unreachable;
        }
        writer.writeByte(']') catch unreachable;
    }
    const text = writer.buffered();
    const head = std.fmt.bufPrint(out, "HTTP/1.1 200 OK\r\nExpires: {s}\r\n{s}Content-Length: {d}\r\n\r\n", .{ &date, extra, text.len }) catch unreachable;
    @memcpy(out[head.len..][0..text.len], text);
    return @intCast(head.len + text.len);
}

/// ESI's answer about a structure: its name, or a 403 where the character may not dock; in
/// a storm now and then the error limit used up, at least once from half way.
fn structureReply(w: *World, bytes: []const u8, out: []u8) u32 {
    const id = std.fmt.parseInt(u32, between(bytes, "Bearer tok", "\r\n"), 10) catch unreachable;
    const structure = std.fmt.parseInt(u64, between(bytes, "/universe/structures/", " "), 10) catch unreachable;
    assert(id >= id_base and structure > structure_base);
    // Made to happen by half way when chance hasn't, so every seed sees it.
    const forced = w.counts.error_limited == 0 and w.tick >= ticks_total / 2;
    if (w.phase == .storm and (w.chance(5) or forced)) {
        w.counts.error_limited += 1;
        return @intCast((std.fmt.bufPrint(out, "HTTP/1.1 420 Error Limited\r\nX-ESI-Error-Limit-Remain: 0\r\nX-ESI-Error-Limit-Reset: 5\r\nContent-Length: 2\r\n\r\n{{}}", .{}) catch unreachable).len);
    }
    if (!docks(id, structure)) {
        w.counts.answered_403 += 1;
        return @intCast((std.fmt.bufPrint(out, "HTTP/1.1 403 Forbidden\r\nContent-Length: 2\r\n\r\n{{}}", .{}) catch unreachable).len);
    }
    w.counts.answered_200 += 1;
    var body: [128]u8 = undefined;
    const text = std.fmt.bufPrint(&body, "{{\"name\":\"S{d}\",\"owner_id\":98000001,\"solar_system_id\":30000142,\"type_id\":35832}}", .{structure}) catch unreachable;
    const head = std.fmt.bufPrint(out, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{text.len}) catch unreachable;
    @memcpy(out[head.len..][0..text.len], text);
    return @intCast(head.len + text.len);
}

fn replyTo(w: *World, bytes: []const u8, out: []u8) u32 {
    if (std.mem.startsWith(u8, bytes, "GET /universe/structures/")) return structureReply(w, bytes, out);
    const index = (std.fmt.parseInt(u32, between(bytes, "/characters/", "/"), 10) catch unreachable) - id_base;
    const part = partOf(bytes);
    if (part == inventory_part) return inventoryReply(w, index, bytes, out);
    if (part == planets_part) return planetsReply(w, index, bytes, out);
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

/// A 401 or 403: part `p` of the character is refused until a new grant, by the guard.
fn applyRefused(w: *World, character_id: u32, user_id: u64, p: u32) u32 {
    const index = character_id - id_base;
    const c = &w.characters[index];
    if (!w.guard(index, p) or World.userOf(index) != user_id) return 0;
    if (!grants(c.scopes, p)) return 0;
    if (c.rows[p]) |*row| row.refused = true else c.rows[p] = .{ .read_at = w.wall(), .expires_at = w.wall(), .refused = true, .etag = 0 };
    return 1;
}

/// Runs a store job as Postgres would, now; returns its row count.
fn apply(w: *World, job: reads.Job) u32 {
    switch (job) {
        .plan => |plan| {
            const index = plan.character_id - id_base;
            const c = &w.characters[index];
            if (!c.linked or !c.token or World.userOf(index) != plan.user_id) return 0;
            const user = World.userOf(index) - 1;
            const ticked: u64 = (@as(u64, @intFromBool(w.ticked[user])) << 1) | (@as(u64, @intFromBool(w.ticked_online[user])) << 2) |
                (@as(u64, @intFromBool(w.ticked_inventory[user])) << 3) | (@as(u64, @intFromBool(w.ticked_planets[user])) << 4);
            plan.out.* = .{ .version = 1, .ciphertext_len = 1, .stored_at_us = c.stamp, .scopes = c.scopes, .ticked = ticked };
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
        .refused => |r| return applyRefused(w, r.character_id, r.user_id, @backingInt(r.part)),
        inline .skills, .queue, .location, .ship, .wallet, .attributes, .online => |stored, tag| {
            const meta = stored.meta;
            const index = meta.character_id - id_base;
            const p: u32 = @backingInt(@field(parts.Part, if (tag == .queue) "skillqueue" else @tagName(tag)));
            // The guard: token, tick, the same person, and the part's scope still granted.
            if (!w.guard(index, p) or World.userOf(index) != meta.user_id) return 0;
            if (tag == .online) w.counts.online_stored += 1;
            if (!grants(w.characters[index].scopes, p)) return 0;
            const etag: u32 = if (meta.etag) |text| std.fmt.parseInt(u32, text[2 .. text.len - 1], 10) catch unreachable else 0;
            w.characters[index].rows[p] = .{ .read_at = w.wall(), .expires_at = meta.expires, .refused = false, .etag = etag };
            w.characters[index].data[p] = true;
            return 1;
        },
        .inventory => |inventory_step| return applyInventory(w, inventory_step),
        .planets => |planets_step| return applyPlanets(w, planets_step),
        // No contracts, projects, industry jobs, dens or fleet part is ever due here (nobody
        // ticks their features, and no commander asks): a job that asks to store one is a fault.
        .contracts, .projects, .jobs, .dens, .fleet => {
            w.fail("a {s} store with no such part due", .{@tagName(std.meta.activeTag(job))});
            return 0;
        },
    }
}

/// The planets statements' guard: the token holding the scope, the tick, the person.
fn planetsGuard(w: *const World, index: u32, user: u64) bool {
    const c = &w.characters[index];
    return w.guard(index, planets_part) and World.userOf(index) == user and grants(c.scopes, planets_part);
}

/// Runs one planets statement as Postgres would, by migration 29's rules.
fn applyPlanets(w: *World, job: colonies_walk.Job) u32 {
    switch (job) {
        .begin => |b| {
            const index = b.character_id - id_base;
            if (!planetsGuard(w, index, b.user_id)) return 0;
            const colonies = &w.characters[index].colonies;
            colonies.latest += 1;
            colonies.dropOthers(colonies.shown);
            b.out.* = colonies.latest;
            return 1;
        },
        .colony => |k| {
            const index = k.character_id - id_base;
            const colonies = &w.characters[index].colonies;
            if (!planetsGuard(w, index, k.user_id) or colonies.latest != k.read) return 0;
            const planet = k.colony.planet_id;
            if (planet <= planet_base or planet > planet_base + 2) w.fail("{d}: a colony ESI never listed", .{k.character_id});
            if (k.layout.pins_count != 1 or k.layout.contents_count != 1) w.fail("{d}: colony {d} stored without its pins", .{ k.character_id, planet });
            if (colonies.len == colony_rows_max) {
                w.fail("{d}: more colonies than the model holds", .{k.character_id});
                return 0;
            }
            colonies.rows[colonies.len] = .{ .read = @intCast(k.read), .planet = planet };
            colonies.len += 1;
            return 1;
        },
        .switch_read => |done| {
            const index = done.character_id - id_base;
            const c = &w.characters[index];
            if (!planetsGuard(w, index, done.user_id) or c.colonies.latest != done.read) return 0;
            const stored = c.colonies.planetsOf(@intCast(done.read));
            if (stored != c.listed & ~c.gone) w.fail("{d}: read {d} switched with colonies {b}, ESI listed {b} less {b}", .{ done.character_id, done.read, stored, c.listed, c.gone });
            c.colonies.shown = @intCast(done.read);
            c.colonies.dropOthers(c.colonies.shown);
            c.rows[planets_part] = .{ .read_at = w.wall(), .expires_at = done.expires, .refused = false, .etag = 0 };
            c.data[planets_part] = true;
            w.counts.planets_switched += 1;
            return 1;
        },
        .stop => |stop| {
            const index = stop.character_id - id_base;
            const c = &w.characters[index];
            if (!planetsGuard(w, index, stop.user_id) or c.colonies.latest != stop.read) return 0;
            c.rows[planets_part] = .{ .read_at = w.wall(), .expires_at = stop.expires, .refused = false, .etag = 0 };
            w.counts.planets_stopped += 1;
            return 1;
        },
        .refused => |r| return applyRefused(w, r.character_id, r.user_id, planets_part),
    }
}

/// ESI's answer to a planets request: the list of the current version, or a colony's
/// layout, a 404 for one that went.
fn planetsReply(w: *World, index: u32, bytes: []const u8, out: []u8) u32 {
    const c = &w.characters[index];
    const version = c.version[planets_part];
    var date: [29]u8 = undefined;
    httpDate(w.wall() + w.draw(400), &date);
    const head_end = std.mem.find(u8, bytes, " HTTP/1.1").?;
    var body: [512]u8 = undefined;
    var text: []const u8 = undefined;
    if (std.mem.endsWith(u8, bytes[0..head_end], "/planets")) {
        if (w.chance(3)) {
            w.counts.answered_403 += 1;
            return @intCast((std.fmt.bufPrint(out, "HTTP/1.1 403 Forbidden\r\nContent-Length: 2\r\n\r\n{{}}", .{}) catch unreachable).len);
        }
        c.listed = listedIn(version);
        c.gone = 0;
        const colony = "{{\"last_update\":\"2026-12-24T10:00:00Z\",\"num_pins\":1,\"owner_id\":1,\"planet_id\":{d},\"planet_type\":\"lava\",\"solar_system_id\":30000142,\"upgrade_level\":{d}}}";
        text = if (c.listed & 0b100 != 0)
            std.fmt.bufPrint(&body, "[" ++ colony ++ "," ++ colony ++ "]", .{ planet_base + 1, version % 6, planet_base + 2, version % 6 }) catch unreachable
        else
            std.fmt.bufPrint(&body, "[" ++ colony ++ "]", .{ planet_base + 1, version % 6 }) catch unreachable;
    } else {
        const planet = std.fmt.parseInt(u32, between(bytes, "/planets/", " "), 10) catch unreachable;
        const bit = @as(u8, 1) << @intCast(planet - planet_base);
        if (bit & listedIn(version) == 0 or (planet == planet_base + 2 and version % 3 == 0)) {
            c.gone |= bit;
            w.counts.planets_gone += 1;
            return @intCast((std.fmt.bufPrint(out, "HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\n\r\n{{}}", .{}) catch unreachable).len);
        }
        text = std.fmt.bufPrint(&body, "{{\"links\":[],\"routes\":[],\"pins\":[{{\"pin_id\":{d},\"type_id\":2848,\"latitude\":0,\"longitude\":0," ++
            "\"contents\":[{{\"type_id\":2268,\"amount\":{d}}}]}}]}}", .{ planet, version }) catch unreachable;
    }
    w.counts.answered_200 += 1;
    const head = std.fmt.bufPrint(out, "HTTP/1.1 200 OK\r\nExpires: {s}\r\nContent-Length: {d}\r\n\r\n", .{ &date, text.len }) catch unreachable;
    @memcpy(out[head.len..][0..text.len], text);
    return @intCast(head.len + text.len);
}

/// The inventory statements' guard: the token holding both scopes, the tick, the person.
fn inventoryGuard(w: *const World, index: u32, user: u64) bool {
    assert(index < characters_max);
    assert(user >= 1);
    return w.guard(index, inventory_part) and World.userOf(index) == user and grants(w.characters[index].scopes, inventory_part);
}

fn addRows(w: *World, index: u32, read: u32, kind: StoredKind, ids: anytype) void {
    const inv = &w.characters[index].inventory;
    assert(read == inv.latest);
    for (ids) |*row| {
        if (inv.has(read, kind, row.item_id)) continue;
        if (inv.len == inventory_rows_max) return w.fail("{d}: more inventory rows than the model holds", .{id_base + index});
        const location: u64 = if (@hasField(@TypeOf(row.*), "location_id") and kind == .item) row.location_id else 0;
        inv.rows[inv.len] = .{ .read = read, .kind = kind, .item_id = row.item_id, .location = location };
        inv.len += 1;
    }
}

/// The items of `read` past `after` a pilot can name, in order: the model's unpacked ships.
fn wanted(inv: *const Inventory, read: u32, after: u64, out: *[walk.names_max]u64) u32 {
    var count: u32 = 0;
    var last = after;
    while (count < walk.names_max) : (count += 1) {
        var best: ?u64 = null;
        for (inv.rows[0..inv.len]) |row| {
            if (row.read != read or row.kind != .item or row.item_id % 10 != 0 or row.item_id <= last) continue;
            if (best == null or row.item_id < best.?) best = row.item_id;
        }
        out[count] = best orelse break;
        last = out[count];
    }
    return count;
}

/// Runs one inventory statement as Postgres would, by migration 22's rules.
fn applyInventory(w: *World, job: walk.Job) u32 {
    switch (job) {
        .begin => |b| {
            const index = b.character_id - id_base;
            if (!inventoryGuard(w, index, b.user_id)) return 0;
            const inv = &w.characters[index].inventory;
            inv.latest += 1;
            inv.dropOthers(inv.shown);
            b.out.* = inv.latest;
            return 1;
        },
        inline .items, .blueprints, .names => |page, tag| {
            const index = page.character_id - id_base;
            if (!inventoryGuard(w, index, page.user_id) or w.characters[index].inventory.latest != page.read) return 0;
            const kind: StoredKind = switch (tag) {
                .items => .item,
                .blueprints => .blueprint,
                else => .name,
            };
            if (kind == .name) w.counts.inventory_names += page.rows.len;
            addRows(w, index, @intCast(page.read), kind, page.rows);
            return 1;
        },
        .wanted => |q| return wanted(&w.characters[q.character_id - id_base].inventory, @intCast(q.read), q.after, q.out),
        .switch_read => |done| {
            const index = done.character_id - id_base;
            const c = &w.characters[index];
            if (!inventoryGuard(w, index, done.user_id) or c.inventory.latest != done.read) return 0;
            w.checkWhole(index, @intCast(done.read));
            c.inventory.shown = @intCast(done.read);
            c.inventory.dropOthers(c.inventory.shown);
            c.inventory.addRows(c.inventory.shown);
            c.rows[inventory_part] = .{ .read_at = w.wall(), .expires_at = done.expires, .refused = false, .etag = 0 };
            c.data[inventory_part] = true;
            w.counts.inventory_switched += 1;
            return 1;
        },
        .stop => |stop| {
            const index = stop.character_id - id_base;
            const c = &w.characters[index];
            if (!inventoryGuard(w, index, stop.user_id) or c.inventory.latest != stop.read) return 0;
            c.rows[inventory_part] = .{ .read_at = w.wall(), .expires_at = stop.expires, .refused = false, .etag = 0 };
            w.counts.inventory_stopped += 1;
            return 1;
        },
        .refused => |r| return applyRefused(w, r.character_id, r.user_id, inventory_part),
        .structures => |q| {
            const c = &w.characters[q.character_id - id_base];
            const count = wantedStructures(w, q.character_id - id_base, @intCast(q.read), q.out);
            @memcpy(c.wanted[0..count], q.out[0..count]);
            c.wanted_len = count;
            return count;
        },
        .structure => |k| {
            // The name and system kept must be ESI's answer about this very structure.
            if (k.name.len > 0) {
                var expected: [32]u8 = undefined;
                const name = std.fmt.bufPrint(&expected, "S{d}", .{k.structure_id}) catch unreachable;
                if (!std.mem.eql(u8, name, k.name) or k.system_id != 30000142) w.fail("{d}: structure {d} kept with another's answer", .{ k.character_id, k.structure_id });
            }
            return keepStructure(w, k.character_id - id_base, k.user_id, k.structure_id, k.name.len > 0);
        },
    }
}

/// The structures the items of `read` are in, in order, at most a batch: none this
/// character was answered about lately, none another of its person's characters has a
/// name for, by migration 26's rules.
fn wantedStructures(w: *World, index: u32, read: u32, out: *[walk.structures_max]u64) u32 {
    const inv = &w.characters[index].inventory;
    var count: u32 = 0;
    var last: u64 = 0;
    while (count < walk.structures_max) : (count += 1) {
        var best: ?u64 = null;
        for (inv.rows[0..inv.len]) |row| {
            if (row.read != read or row.kind != .row or row.location <= structure_base or row.location <= last) continue;
            if (best != null and row.location >= best.?) continue;
            if (structureSkipped(w, index, row.location)) continue;
            best = row.location;
        }
        out[count] = best orelse break;
        last = out[count];
    }
    assert(count <= walk.structures_max);
    return count;
}

fn structureSkipped(w: *World, index: u32, structure: u64) bool {
    assert(index < characters_max);
    if (w.characters[index].inventory.keptOf(structure)) |k| {
        const kept_s: i64 = if (k.named) esi.structures_store.name_kept_s else esi.structures_store.refusal_kept_s;
        if (k.asked_at > w.wall() - kept_s) return true;
    }
    for (&w.characters, 0..) |*other, at| {
        if (at == index or !other.linked or World.userOf(@intCast(at)) != World.userOf(index)) continue;
        const k = other.inventory.keptOf(structure) orelse continue;
        if (k.named) return true;
    }
    return false;
}

/// Keeps one structure's answer for the character, under the inventory guard.
fn keepStructure(w: *World, index: u32, user: u64, structure: u64, named: bool) u32 {
    assert(index < characters_max);
    assert(structure > structure_base and structure <= structure_base + 3);
    if (!inventoryGuard(w, index, user)) return 0;
    const inv = &w.characters[index].inventory;
    if (named) w.counts.structures_named += 1 else w.counts.structures_refused += 1;
    if (inv.keptOf(structure)) |k| {
        k.* = .{ .id = structure, .named = named, .asked_at = w.wall() };
        return 1;
    }
    if (inv.structures_len == structures_kept_max) {
        w.fail("{d}: more structures than the model holds", .{id_base + index});
        return 1;
    }
    inv.structures[inv.structures_len] = .{ .id = structure, .named = named, .asked_at = w.wall() };
    inv.structures_len += 1;
    return 1;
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
        if (job == .plan) {
            const at = job.plan.character_id - id_base;
            const kind: Kind = if (wl.jobs.slots[index].sweep) .sweep else .pilot;
            w.snapshots[at] = .{ .character = at, .due = w.wantedDue(at, w.wall(), kind), .live = true };
        }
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
                for (0..characters_max) |i| if (World.userOf(@intCast(i)) == user + 1) w.forgetFeature(@intCast(i), parts.Part.skills.feature());
            }
            w.ticked[user] = !w.ticked[user];
        },
        7 => {
            const user = w.draw(users_max);
            if (w.ticked_planets[user]) {
                w.counts.planets_unticks += 1;
                for (0..characters_max) |i| if (World.userOf(@intCast(i)) == user + 1) w.forgetFeature(@intCast(i), parts.Part.planets.feature());
            }
            w.ticked_planets[user] = !w.ticked_planets[user];
        },
        6 => {
            const user = w.draw(users_max);
            if (w.ticked_inventory[user]) {
                w.counts.inventory_unticks += 1;
                for (0..characters_max) |i| if (World.userOf(@intCast(i)) == user + 1) w.forgetFeature(@intCast(i), parts.Part.inventory.feature());
            }
            w.ticked_inventory[user] = !w.ticked_inventory[user];
        },
        5 => tickOnline(w, w.draw(users_max)),
        1 => if (c.linked) {
            w.counts.removals += 1;
            c.linked = false;
            c.token = false;
            w.forget(index);
        } else {
            c.* = .{ .version = c.version, .blueprint_version = c.blueprint_version };
        },
        2, 3 => if (c.linked) grant(w, index),
        4 => if (c.token) {
            w.counts.revokes += 1;
            c.revoked = true;
        },
        else => {},
    }
    // Only the parts read here change: the industry jobs, the contracts lists and the
    // projects are skipped.
    const drawn = w.draw(parts_count - 4);
    c.version[if (drawn >= industry_part) drawn + 4 else drawn] += @intFromBool(w.chance(20));
    c.blueprint_version += @intFromBool(w.chance(3));
    w.fold(index);
}

/// A login stores a token: a new row, or one that replaces a row whose scopes it covers.
/// What was read stays, and so does the structures list a running inventory walk asks from.
fn grant(w: *World, index: u32) void {
    const c = &w.characters[index];
    const held: u16 = if (w.chance(70)) all_scopes else @intCast(1 + w.draw(all_scopes));
    if (c.token and c.scopes & held != c.scopes) return;
    w.counts.grants += 1;
    if (held != all_scopes) w.counts.partial_grants += 1;
    w.stamps += 1;
    c.* = .{ .token = true, .scopes = held, .stamp = w.stamps, .rows = c.rows, .data = c.data, .version = c.version, .blueprint_version = c.blueprint_version, .inventory = c.inventory, .colonies = c.colonies, .listed = c.listed, .gone = c.gone, .wanted_len = c.wanted_len, .wanted = c.wanted };
    // A new grant clears refused marks, and makes the due row due at once.
    for (&c.rows) |*row| if (row.*) |*r| {
        r.refused = false;
    };
    if (w.ticked_online[World.userOf(index) - 1]) w.due_at[index] = @min(w.due_at[index] orelse w.wall(), w.wall());
}

/// A person ticks or unticks Last time in game: a due row for each of their characters
/// with a token, or every row of it gone.
fn tickOnline(w: *World, user: u32) void {
    const on = !w.ticked_online[user];
    w.ticked_online[user] = on;
    if (!on) w.counts.online_unticks += 1;
    for (0..characters_max) |i| {
        const index: u32 = @intCast(i);
        if (World.userOf(index) != user + 1) continue;
        if (!on) {
            w.forgetFeature(index, parts.Part.online.feature());
        } else if (w.characters[index].linked and w.characters[index].token and w.due_at[index] == null) {
            w.due_at[index] = w.wall();
        }
    }
}

/// Runs the claim as Postgres would: up to `limit` due rows, longest due first, each moved
/// a day on.
fn claim(w: *World, out: *[esi.online_sweep.claim_max]esi.online.Claimed, limit: u8) u8 {
    var rows: u8 = 0;
    while (rows < limit) : (rows += 1) {
        var best: ?u32 = null;
        for (w.due_at, 0..) |due, i| {
            const at = due orelse continue;
            if (at > w.wall()) continue;
            if (best == null or at < w.due_at[best.?].?) best = @intCast(i);
        }
        const index = best orelse break;
        w.due_at[index] = w.wall() + esi.online.due_s;
        out[rows] = .{ .character_id = id_base + index, .user_id = World.userOf(index) };
    }
    return rows;
}

/// Ends the claim when it is ready: its rows, or a failure in a storm; then notes each
/// character claimed.
fn finishClaim(wl: *Workload) void {
    const w = &wl.world;
    const out = wl.online_store.out orelse return;
    if (wl.online_store.ready > w.tick) return;
    const limit = wl.online_store.limit;
    wl.online_store.out = null;
    w.counts.claims += 1;
    if (w.phase == .storm and w.chance(8)) {
        w.counts.store_failures += 1;
        return wl.sweep.onClaimed(error.StoreFailed, w.now(), w.wall());
    }
    const rows = claim(w, out, limit);
    w.counts.claimed += rows;
    for (out[0..rows]) |claimed| {
        const index = claimed.character_id - id_base;
        // One a pilot's job holds is read too, once that job ends.
        w.counts.claimed_held += @intFromBool(wl.jobs.holds(claimed.character_id));
        w.claim_due[index] = w.phase == .calm and w.wantedDue(index, w.wall(), .sweep) != 0;
        w.claimed_at[index] = w.wall();
    }
    w.fold(0xc1a1 +% @as(u64, rows));
    wl.sweep.onClaimed(.{ .rows = rows, .full = rows == limit }, w.now(), w.wall());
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
            continue;
        };
    }
}

fn beginCalm(wl: *Workload) void {
    const w = &wl.world;
    // A calm starts clean: what the storm left out settles first.
    assert(w.tick == w.phase_end - calm_ticks + calm_settle_ticks);
    w.calm_start = w.tick;
    w.calm_checked = false;
    for (0..characters_max) |index| w.calm_due[index] = w.wantedDue(@intCast(index), w.wall(), .pilot);
    w.claim_due = @splat(false);
    // Two people tick Last time in game as the calm starts, so its sweep has first reads to
    // make: a character read once is not due again for 20 hours.
    var ticks: u32 = 0;
    for (0..users_max) |user| {
        if (ticks == 2 or w.ticked_online[user] or w.chance(50)) continue;
        tickOnline(w, @intCast(user));
        ticks += 1;
    }
    requestReads(wl, true);
}

fn checkCalm(w: *World) void {
    for (&w.characters, 0..) |*c, index| {
        if (c.revoked) continue;
        for (0..parts_count) |p| {
            if (w.calm_due[index] & (@as(u16, 1) << @intCast(p)) == 0) continue;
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

/// Every character the sweep claimed in this calm while its last time in game was wanted
/// and due has it read since, or refused.
fn checkCalmOnline(w: *World) void {
    for (&w.characters, 0..) |*c, index| {
        if (!w.claim_due[index] or c.revoked) continue;
        const row = c.rows[online_part] orelse {
            w.fail("{d}: claimed in a calm, last time in game never read", .{id_base + index});
            continue;
        };
        // A claim in the calm's last moments may still be in its read: the sweep claims
        // again an hour after a read now, so one can come that late.
        if (w.claimed_at[index].? > w.wall() - calm_settle_ticks) continue;
        if (!row.refused and row.read_at < w.claimed_at[index].?) w.fail("{d}: claimed in a calm, not read since", .{id_base + index});
        w.counts.online_checked += 1;
    }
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
    finishClaim(wl);
    wl.sweep.tick(w.now());
    finishJobs(wl);
    wl.q.checkInvariants();
    wl.jobs.checkInvariants();
    w.checkRows();
    if (w.phase == .calm and !w.calm_checked and w.tick == w.calm_start + calm_check_ticks) checkCalm(w);
    if (w.phase == .calm and w.tick == w.calm_start + calm_online_ticks) checkCalmOnline(w);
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
    w.ticked_online = @splat(false);
    for (&w.ticked_inventory, 0..) |*ticked, user| ticked.* = user % 3 != 1;
    for (&w.ticked_planets, 0..) |*ticked, user| ticked.* = user % 3 != 2;
    w.due_at = @splat(null);
    w.claim_due = @splat(false);
    w.claimed_at = @splat(null);
    for (0..users_max) |user| if (user % 3 != 0) tickOnline(w, @intCast(user));
    for (0..characters_max) |index| if (index % 5 != 0) grant(w, @intCast(index));
    start(wl);
    while (w.tick < ticks_total) try step(wl);
    const c = w.counts;
    // Every outcome is reached on the seed CI runs; another seed may miss a rare one, and
    // still checks every rule.
    const reached = [_]struct { []const u8, u64 }{
        .{ "calms", c.calms_checked },                   .{ "304", c.answered_304 },                    .{ "403", c.answered_403 },
        .{ "guard stops", c.guard_stopped },             .{ "refused refreshes", c.refresh_refused },   .{ "partial grants", c.partial_grants },
        .{ "restarts", c.restarts },                     .{ "online stored", c.online_stored },         .{ "online unticks", c.online_unticks },
        .{ "online checked", c.online_checked },         .{ "claims", c.claims },                       .{ "claims held", c.claimed_held },
        .{ "inventory switched", c.inventory_switched }, .{ "inventory stopped", c.inventory_stopped }, .{ "inventory names", c.inventory_names },
        .{ "inventory unticks", c.inventory_unticks },   .{ "planets switched", c.planets_switched },   .{ "planets stopped", c.planets_stopped },
        .{ "planets gone", c.planets_gone },             .{ "planets unticks", c.planets_unticks },
    };
    if (seed == coverage_seed) {
        for (reached) |outcome| if (outcome[1] == 0) {
            std.debug.print("sim character_reads: seed {d} never reached {s}\n", .{ seed, outcome[0] });
            return error.InvariantBroken;
        };
    }
    return c;
}

/// The seed CI runs, on which every outcome must be reached.
const coverage_seed: u64 = 1;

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
