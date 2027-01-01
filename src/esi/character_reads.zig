//! Read jobs for a pilot's own characters (roadmap core 59): each job reads one
//! character's due parts with its own token.
//!
//! Job:
//!   A job is for one character and the person it belongs to. In order: plan (read the
//!   token, its scopes, the person's tick and each part's esi_reads row); refresh the token
//!   at EVE; store the new refresh token; ask ESI for each part that is wanted and due, in
//!   the live lane; store each answer as it comes; wipe the access token. A job with
//!   nothing due ends after its plan, without a refresh.
//!
//!   The access token lives only in the job's slot, and is wiped when the job ends: never
//!   in Postgres, a log or a later job. A refused refresh deletes the token row, so the
//!   character needs a new grant; a failed one changes nothing and ends the job with a
//!   named outcome. A 401 or 403 marks the part refused until a new grant; a 304 moves its
//!   times; any other failure keeps what was stored. A store that writes nothing means the
//!   character, its token or its tick went while the job ran: the job ends there.
//!
//!   `running_max` jobs run at once and `waiting_max` wait, at most one per character
//!   whether waiting or running. A full queue is refused at once. Nothing is held across a
//!   restart: what was due stays due.
//!
//!   A pilot's job reads My characters' parts. The sweeps (src/esi/online_sweep.zig's,
//!   for last times in game and for alerts' skill queues) start jobs of their own that
//!   read only the one part each sweep names, in the background lane. At most `sweep_max`
//!   run at once, so a pilot's own page always finds room. A claimed character that has a
//!   job already (another sweep's, or its pilot's) is read as soon as that job ends: until
//!   then its job waits, counted among the `sweep_max`, so no claim is ever lost to
//!   another. When both sweeps want room they take turns: the one whose turn it isn't gets
//!   none until the other has claimed.
//!
//! Generic over the store (`submit(*Store, slot: u8, Job, now: u64) error{Busy}!void`, its
//! result handed back through `onStored`), the refresher (src/tokens/refresh.zig's
//! `start`, `finish`, `result` and `release`, its pool results handed back through
//! `onFetched`) and the ESI queue (src/esi/queue.zig, its answers under `esiTag` handed
//! back through `onAnswer`), so the simulator drives the same code.
//!
//! Inputs:
//!   Requests (character, person); the monotonic and wall clocks; store results; refresh
//!   results; ESI answers (untrusted, parsed with named errors).
//!
//! Outputs:
//!   Store jobs; refreshes; ESI requests; `counts`.
//!
//! Limits (src/constants.zig):
//!   character_reads_running_max, character_reads_waiting_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const tls = @import("../net/tls.zig");
const seal = @import("../tokens/seal.zig");
const refresh = @import("../tokens/refresh.zig");
const route = @import("route.zig");
const queue = @import("queue.zig");
const answer_reader = @import("answer.zig");
const cache = @import("cache.zig");
const parts = @import("character_parts.zig");
const store = @import("character_store.zig");
const walk_mod = @import("inventory_walk.zig");
const colonies_mod = @import("planets_walk.zig");
const contracts_mod = @import("contracts_walk.zig");
const projects_mod = @import("projects_walk.zig");
const dens_mod = @import("dens_walk.zig");
const fleet_mod = @import("fleet_walk.zig");
const industry_jobs = @import("industry_jobs.zig");
const time_in_game = @import("time_in_game.zig");

pub const running_max = constants.character_reads_running_max;
pub const waiting_max = constants.character_reads_waiting_max;
pub const sweep_max = constants.online_sweep_jobs_max;

const Part = parts.Part;
const Planned = store.Planned;

/// The ESI requests' tags: this base plus the slot.
const esi_tag_base: u64 = 0xc4a0_0000;
/// The refreshes' tags in the outgoing pool: this base plus the slot. Bit 62 keeps them
/// apart from the login's exchanges, whose tags put a turn above 16 bits of index and would
/// need 2^46 turns to reach it, and from the ESI queue's, which set bit 63.
const refresh_tag_base: u64 = 1 << 62;

comptime {
    assert(running_max <= std.math.maxInt(u8));
    assert(waiting_max <= std.math.maxInt(u16));
    assert((esi_tag_base & queue.tag_marker) == 0 and (refresh_tag_base & queue.tag_marker) == 0);
    assert(esi_tag_base + running_max <= refresh_tag_base);
    assert(sweep_max > 0 and sweep_max < running_max);
    assert(parts.all.len <= 16); // One bit a part in `Slot.due`.
    // An ended inventory read ends its job: nothing comes after it.
    assert(@backingInt(parts.Part.inventory) == parts.all.len - 1);
    // An ended planets read goes on to the inventory, the part after it.
    assert(@backingInt(parts.Part.planets) + 1 == @backingInt(parts.Part.inventory));
    // An ended contracts or projects read goes on to the part after it, which is never
    // past the end.
    assert(@backingInt(parts.Part.corp_contracts) + 1 == @backingInt(parts.Part.corp_projects));
    assert(@backingInt(parts.Part.corp_projects) + 1 == @backingInt(parts.Part.dens));
    // An ended dens read goes on to the planets, the part after it.
    assert(@backingInt(parts.Part.dens) + 1 == @backingInt(parts.Part.planets));
    // An ended fleet read goes on to the part after it.
    assert(@backingInt(parts.Part.fleet) + 1 < parts.all.len);
}

pub fn esiTag(slot: u8) u64 {
    assert(slot < running_max);
    return esi_tag_base + slot;
}

pub fn refreshTag(slot: u8) u64 {
    assert(slot < running_max);
    return refresh_tag_base + slot;
}

/// Whether `tag` is one of the jobs' ESI requests.
pub fn isEsiTag(tag: u64) bool {
    const result = tag >= esi_tag_base and tag < esi_tag_base + running_max;
    assert(!result or tag & queue.tag_marker == 0);
    return result;
}

/// Whether `tag` is one of the jobs' refreshes.
pub fn isRefreshTag(tag: u64) bool {
    const result = tag >= refresh_tag_base and tag < refresh_tag_base + running_max;
    assert(!result or tag & queue.tag_marker == 0);
    return result;
}

/// Whether a sweep reads `part`: last time in game (src/esi/online.zig), or an alert's
/// skill queue, colonies, industry jobs or mercenary dens (src/alerts/watch.zig).
pub fn isSweepPart(part: Part) bool {
    const result = part == .online or part == .skillqueue or part == .planets or part == .industry_jobs or part == .dens or isSweepOnly(part);
    assert(!result or part.gap() > 0);
    return result;
}

/// Whether only a sweep reads `part`, never a pilot's own job: last time in game, and
/// contracts and projects, which no page of the pilot's shows.
pub fn isSweepOnly(part: Part) bool {
    const result = part == .online or part == .contracts or part == .corp_contracts or part == .corp_projects;
    assert(!result or part.feature() != 1);
    assert(!result or part != .skillqueue);
    return result;
}

/// The sweeps' parts, in the order the turn goes round.
const sweep_parts = [_]Part{ .online, .skillqueue, .planets, .industry_jobs, .dens, .contracts, .corp_contracts, .corp_projects };

/// How the sweeps share the `sweep_max` jobs. A claim that is out holds the room it asked
/// for until it ends, so another sweep never claims the same slots. A sweep that asked for
/// room wants it until it claims some; while the one whose turn it is wants room, no other
/// gets any, and a claim for some passes the turn to the next sweep round that wants room.
/// A claim of none (one that only judges) leaves the sweep wanting, so no other can keep
/// every slot to itself.
pub const SweepShare = struct {
    turn: Part = .online,
    /// One bit a part: its sweep wants room.
    wanting: u16 = 0,
    /// Room held by each sweep's claim that is out, in `sweep_parts`' order.
    held: [sweep_parts.len]u32 = @splat(0),

    fn heldTotal(share: *const SweepShare) u32 {
        var total: u32 = 0;
        for (share.held) |held| total += held;
        assert(total <= sweep_max);
        assert(isSweepPart(share.turn));
        return total;
    }

    /// The room `part`'s sweep may claim of `free`, the sweep jobs that could start now.
    pub fn room(share: *SweepShare, part: Part, free: u32) u32 {
        assert(free <= sweep_max);
        share.wanting |= bitOf(part);
        const turn_wants = share.wanting & bitOf(share.turn) != 0;
        if (share.turn != part and turn_wants) return 0;
        return free -| share.heldTotal();
    }

    pub fn claiming(share: *SweepShare, part: Part, limit: u32) void {
        assert(share.held[indexOf(part)] == 0);
        assert(share.heldTotal() + limit <= sweep_max);
        share.held[indexOf(part)] = limit;
        if (limit == 0) return;
        share.wanting &= ~bitOf(part);
        // The next sweep round that wants room, or else simply the next that isn't a
        // contracts or projects sweep: those take the turn only while they want room, so the others
        // keep the order they had without them.
        const from = indexOf(part);
        var fallback: ?Part = null;
        var found: ?Part = null;
        for (1..sweep_parts.len) |step| {
            const candidate = sweep_parts[(from + step) % sweep_parts.len];
            if (share.wanting & bitOf(candidate) != 0) {
                found = candidate;
                break;
            }
            if (fallback == null and !alertOnly(candidate)) fallback = candidate;
        }
        share.turn = found orelse fallback orelse sweep_parts[(from + 1) % sweep_parts.len];
        assert(isSweepPart(share.turn));
    }

    pub fn claimed(share: *SweepShare, part: Part, limit: u32) void {
        assert(share.held[indexOf(part)] == limit);
        assert(limit <= sweep_max);
        share.held[indexOf(part)] = 0;
    }

    /// Whether `part`'s sweep is one of the contracts or projects sweeps, which take the
    /// turn only while they want room.
    fn alertOnly(part: Part) bool {
        assert(isSweepPart(part));
        const result = part == .contracts or part == .corp_contracts or part == .corp_projects;
        assert(!result or isSweepOnly(part));
        return result;
    }

    fn indexOf(part: Part) usize {
        assert(isSweepPart(part));
        const index = std.mem.findScalar(Part, &sweep_parts, part).?;
        assert(index < sweep_parts.len);
        return index;
    }

    fn bitOf(part: Part) u16 {
        assert(isSweepPart(part));
        return @as(u16, 1) << @intCast(@backingInt(part));
    }
};

pub const Meta = struct { character_id: u32, user_id: u64, etag: ?[]const u8, expires: i64 };

/// What the store is asked to do. Every result is a row count: 0 means nothing was found
/// or written.
pub const Job = union(enum) {
    /// Decode the plan's row into `out`.
    plan: struct { character_id: u32, user_id: u64, out: *Planned },
    refreshed: struct { character_id: u32, sealed: *const seal.Sealed, stored_at_us: i64 },
    forget: struct { character_id: u32, stored_at_us: i64 },
    skills: struct { meta: Meta, summary: parts.Skills, list: []const parts.Skill },
    queue: struct { meta: Meta, list: []const parts.QueueEntry },
    location: struct { meta: Meta, location: parts.Location },
    ship: struct { meta: Meta, ship: *const parts.Ship },
    wallet: struct { meta: Meta, cents: i64 },
    attributes: struct { meta: Meta, read: parts.Attributes },
    online: struct { meta: Meta, seen: ?i64, session: ?time_in_game.Session, due_s: u32 },
    jobs: struct { meta: Meta, list: []const industry_jobs.Job },
    unchanged: struct { character_id: u32, part: Part, expires: i64 },
    refused: struct { character_id: u32, user_id: u64, part: Part },
    /// A step of an inventory read (src/esi/inventory_walk.zig).
    inventory: walk_mod.Job,
    /// A step of a planets read (src/esi/planets_walk.zig).
    planets: colonies_mod.Job,
    /// A step of a contracts read (src/esi/contracts_walk.zig).
    contracts: contracts_mod.Job,
    /// A step of a corporation projects read (src/esi/projects_walk.zig).
    projects: projects_mod.Job,
    /// A step of a mercenary dens read (src/esi/dens_walk.zig).
    dens: dens_mod.Job,
    /// How a commander's fleet read ended (src/esi/fleet_walk.zig).
    fleet: fleet_mod.Job,
};

pub const StoreError = error{StoreFailed};

/// How a job ended.
pub const Outcome = enum(u8) {
    /// Every due part was asked for.
    done,
    /// Nothing was wanted and due: no refresh, no request.
    nothing_due,
    /// The character isn't the person's, has no token, or went while the job ran.
    gone,
    /// EVE refused the refresh: the token row is deleted.
    grant_refused,
    /// The refresh failed: nothing changed.
    refresh_failed,
    /// The stored token didn't open.
    token_unreadable,
    /// A login stored a new token while the job ran: the refreshed one wasn't kept.
    token_changed,
    /// Refreshed, but the access token couldn't be checked: nothing was asked for.
    access_unverifiable,
    /// A store failed before any part was asked for.
    store_failed,
};

pub const Counts = struct {
    requested: u64 = 0,
    already: u64 = 0,
    refused_full: u64 = 0,
    started: u64 = 0,
    /// Jobs the sweep started, and those it asked for that couldn't start.
    sweep_started: u64 = 0,
    sweep_refused: u64 = 0,
    ended: [@typeInfo(Outcome).@"enum".field_names.len]u64 = @splat(0),
    asked: [parts.all.len]u64 = @splat(0),
    stored: [parts.all.len]u64 = @splat(0),
    unchanged: [parts.all.len]u64 = @splat(0),
    refused: [parts.all.len]u64 = @splat(0),
    /// No answer, an unexpected status, an unreadable answer or a failed store: what was
    /// stored stays.
    failed: [parts.all.len]u64 = @splat(0),
};

pub const Requested = enum(u8) { queued, already };

const Phase = enum(u8) { free, plan, refresh, save_token, forget, ask, store_part, inventory, planets, contracts, projects, dens, fleet };

const Data = union {
    skills: [parts.skills_max]parts.Skill,
    queue: [parts.queue_max]parts.QueueEntry,
    ship: parts.Ship,
    jobs: [industry_jobs.jobs_max]industry_jobs.Job,
};

const Slot = struct {
    phase: Phase = .free,
    /// The phase's action is out: its result is awaited.
    submitted: bool = false,
    character_id: u32 = 0,
    user_id: u64 = 0,
    /// A sweep started this job: it reads only `sweep_part`.
    sweep: bool = false,
    /// A pilot's job was asked for while this one ran, after its plan was made (a
    /// commander's Record, say): the character's job is queued again when this one ends.
    again: bool = false,
    sweep_part: Part = .online,
    /// Parts wanted and due, one bit per part, as planned.
    due: u16 = 0,
    /// The part asked for or being stored.
    part: Part = .skills,
    planned: Planned = .{},
    sealed: seal.Sealed = undefined,
    access_len: u32 = 0,
    access: [refresh.access_size_max]u8 = @splat(0),
    ticket: queue.Ticket = .{ .index = 0, .generation = 0 },
    /// The answer, parsed, until its store ends.
    job: Job = undefined,
    etag_len: u8 = 0,
    etag: [route.etag_size_max]u8 = undefined,
    data: Data = undefined,
    /// The inventory read, while the part asked for is inventory.
    walk: walk_mod.Walk = .{},
    /// The walk's action that couldn't go yet: sent again on the next tick.
    walk_action: walk_mod.Action = .wait,
    /// The planets read, while the part asked for is planets.
    colonies: colonies_mod.Walk = .{},
    /// The planets walk's action that couldn't go yet: sent again on the next tick.
    colonies_action: colonies_mod.Action = undefined,
    /// The contracts read, while the part asked for is one of the contracts lists.
    contract_walk: contracts_mod.Walk = .{},
    /// The contracts walk's action that couldn't go yet: sent again on the next tick.
    contract_action: contracts_mod.Action = .wait,
    /// The corporation projects read, while the part asked for is the projects.
    project_walk: projects_mod.Walk = .{},
    /// The projects walk's action that couldn't go yet: sent again on the next tick.
    project_action: projects_mod.Action = undefined,
    /// The mercenary dens read, while the part asked for is the dens.
    den_walk: dens_mod.Walk = .{},
    /// The dens walk's action that couldn't go yet: sent again on the next tick.
    den_action: dens_mod.Action = undefined,
    /// A commander's fleet read, while the part asked for is the fleet.
    fleet_walk: fleet_mod.Walk = .{},
    /// The fleet walk's action that couldn't go yet: sent again on the next tick.
    fleet_action: fleet_mod.Action = undefined,
};

const Waiting = struct { character_id: u32, user_id: u64 };

/// A sweep's job that waits: its character has a job already, or no slot was free for it.
const SweepWaiting = struct { part: Part, character_id: u32, user_id: u64 };

/// One bit for each of My characters' parts, as in `Slot.due`.
const mine_bits: u16 = bits: {
    var bits: u16 = 0;
    for (parts.mine) |part| bits |= @as(u16, 1) << @backingInt(part);
    break :bits bits;
};

comptime {
    assert(mine_bits != 0 and (mine_bits & (@as(u16, 1) << @backingInt(Part.inventory))) == 0);
}

/// What an online answer stores: its one time, its session (none when the answer can't
/// give one: each such error is a session unknown, and the time is kept still), and when
/// the character is due again.
fn onlineResult(meta: Meta, answer: parts.Online, wall: i64) Job {
    assert(wall >= 0);
    assert(meta.character_id >= 1);
    const session: ?time_in_game.Session = time_in_game.sessionOf(answer, wall) catch |err| switch (err) {
        error.LoginMissing, error.LoginAhead, error.LogoutMissing, error.LogoutBeforeLogin => null,
    };
    const due_s = if (answer.online) time_in_game.online_due_s else time_in_game.offline_due_s;
    return .{ .online = .{ .meta = meta, .seen = answer.seenAt(wall), .session = session, .due_s = due_s } };
}

/// Whether the job in `slot` may still read one of My characters' parts: it isn't planned
/// yet, or such a part at or after the one it is on is due. Parts go in order, so once it
/// is on a later part the earlier ones are done.
fn readsMine(slot: *const Slot) bool {
    assert(@as(u32, slot.due) >> parts.all.len == 0);
    if (slot.phase == .free) return false;
    if (slot.phase == .plan) return true;
    const from: u4 = @intCast(@backingInt(slot.part));
    const ahead: u16 = @as(u16, 0xffff) << from;
    const result = (slot.due & mine_bits & ahead) != 0;
    assert(!result or slot.part != .inventory);
    return result;
}

pub fn Reads(comptime Store: type, comptime Refresh: type, comptime Esi: type) type {
    return struct {
        const Self = @This();

        store: *Store,
        refresher: *Refresh,
        esi: *Esi,
        slots: [running_max]Slot,
        waiting: [waiting_max]Waiting,
        waiting_head: u16,
        waiting_len: u16,
        /// The sweeps' jobs that wait, the oldest first.
        sweeps_waiting: [sweep_max]SweepWaiting,
        sweeps_waiting_len: u8,
        /// How the two sweeps share their jobs.
        sweep_share: SweepShare,
        counts: Counts,

        pub fn init(self: *Self, the_store: *Store, refresher: *Refresh, esi: *Esi) void {
            self.store = the_store;
            self.refresher = refresher;
            self.esi = esi;
            for (&self.slots) |*slot| slot.* = .{};
            self.waiting_head = 0;
            self.waiting_len = 0;
            self.sweeps_waiting_len = 0;
            self.sweep_share = .{};
            self.counts = .{};
            assert(self.running() == 0);
            assert(self.waiting_len == 0);
        }

        /// Queues a job for `character_id` of person `user_id`, unless one is waiting or
        /// running for it already. A full queue is refused at once.
        pub fn request(self: *Self, character_id: u32, user_id: u64) error{ QueueFull, CharacterIdInvalid, UserIdInvalid }!Requested {
            assert(self.waiting_len <= waiting_max);
            if (character_id == 0 or character_id > route.id_max) return error.CharacterIdInvalid;
            if (user_id == 0 or user_id > std.math.maxInt(i64)) return error.UserIdInvalid;
            self.counts.requested += 1;
            if (self.holds(character_id)) {
                self.counts.already += 1;
                // A running job planned before this ask: it may not read what was asked.
                for (&self.slots) |*slot| if (slot.phase != .free and slot.character_id == character_id) {
                    slot.again = true;
                };
                return .already;
            }
            if (self.waiting_len == waiting_max) {
                self.counts.refused_full += 1;
                return error.QueueFull;
            }
            const at = (@as(u32, self.waiting_head) + self.waiting_len) % waiting_max;
            self.waiting[at] = .{ .character_id = character_id, .user_id = user_id };
            self.waiting_len += 1;
            assert(self.holds(character_id));
            return .queued;
        }

        /// Takes a sweep's job reading only `part` for `character_id` of person `user_id`,
        /// unless `sweep_max` sweep jobs run or wait already. It starts at once if it can,
        /// or else waits until its character has no other job and a slot is free.
        pub fn requestSweep(self: *Self, part: Part, character_id: u32, user_id: u64, now: u64, wall: i64) error{ Busy, CharacterIdInvalid, UserIdInvalid }!void {
            assert(self.sweeping() <= sweep_max);
            assert(isSweepPart(part));
            if (character_id == 0 or character_id > route.id_max) return error.CharacterIdInvalid;
            if (user_id == 0 or user_id > std.math.maxInt(i64)) return error.UserIdInvalid;
            if (self.sweeping() == sweep_max) {
                self.counts.sweep_refused += 1;
                return error.Busy;
            }
            self.sweeps_waiting[self.sweeps_waiting_len] = .{ .part = part, .character_id = character_id, .user_id = user_id };
            self.sweeps_waiting_len += 1;
            self.startSweeps(now, wall);
            assert(self.sweeping() <= sweep_max);
        }

        /// Starts each waiting sweep job that can start now, the oldest first; the others
        /// keep their order.
        fn startSweeps(self: *Self, now: u64, wall: i64) void {
            assert(self.sweeps_waiting_len <= sweep_max);
            const waiting = self.sweeps_waiting;
            const count = self.sweeps_waiting_len;
            self.sweeps_waiting_len = 0;
            for (waiting[0..count]) |next| {
                const index = self.sweepSlot(next.character_id) orelse {
                    self.sweeps_waiting[self.sweeps_waiting_len] = next;
                    self.sweeps_waiting_len += 1;
                    continue;
                };
                self.slots[index] = .{ .phase = .plan, .character_id = next.character_id, .user_id = next.user_id, .sweep = true, .sweep_part = next.part };
                self.counts.started += 1;
                self.counts.sweep_started += 1;
                self.advance(index, now, wall);
            }
            assert(self.sweeps_waiting_len <= count);
        }

        /// A free slot for a sweep's job, or null when it may not start now.
        fn sweepSlot(self: *const Self, character_id: u32) ?u8 {
            assert(character_id > 0);
            if (self.sweeping() >= sweep_max or self.holds(character_id)) return null;
            // Waiting pilots' jobs come first: a slot goes to the sweep only when none waits.
            if (self.waiting_len > 0) return null;
            for (&self.slots, 0..) |*slot, index| {
                if (slot.phase == .free) return @intCast(index);
            }
            return null;
        }

        /// How many sweep jobs `part`'s sweep could start now: none while a pilot's job
        /// waits, and the share's rules for the two sweeps (`SweepShare`).
        pub fn sweepRoom(self: *Self, part: Part) u32 {
            assert(isSweepPart(part));
            const sweeps = self.sweeping();
            assert(sweeps <= sweep_max);
            const free = if (self.waiting_len > 0) 0 else @min(sweep_max - sweeps, running_max - self.running());
            return self.sweep_share.room(part, free);
        }

        /// `part`'s sweep sent a claim for `limit` jobs (`SweepShare.claiming`).
        pub fn sweepClaiming(self: *Self, part: Part, limit: u32) void {
            assert(isSweepPart(part));
            assert(limit <= sweep_max);
            self.sweep_share.claiming(part, limit);
        }

        /// `part`'s claim for `limit` ended: its jobs start now, or never (`SweepShare.claimed`).
        pub fn sweepClaimed(self: *Self, part: Part, limit: u32) void {
            assert(isSweepPart(part));
            assert(limit <= sweep_max);
            self.sweep_share.claimed(part, limit);
        }

        /// Sweep jobs running or waiting.
        pub fn sweeping(self: *const Self) u32 {
            var count: u32 = self.sweeps_waiting_len;
            for (&self.slots) |*slot| count += @intFromBool(slot.phase != .free and slot.sweep);
            assert(count <= running_max);
            return count;
        }

        /// Whether a job for the character is running, or a pilot's waits for it. A sweep's
        /// that waits doesn't count: it never keeps a pilot's job out.
        pub fn holds(self: *const Self, character_id: u32) bool {
            assert(character_id > 0);
            for (&self.slots) |*slot| if (slot.phase != .free and slot.character_id == character_id) return true;
            for (0..self.waiting_len) |offset| {
                if (self.waiting[(self.waiting_head + offset) % waiting_max].character_id == character_id) return true;
            }
            return false;
        }

        /// Whether one of the person's jobs waits, or runs with one of My characters' parts
        /// still to read (`readsMine`): a job reading only the inventory doesn't count.
        pub fn busy(self: *const Self, user_id: u64) bool {
            assert(user_id > 0);
            for (&self.slots) |*slot| if (slot.user_id == user_id and readsMine(slot)) return true;
            for (0..self.waiting_len) |offset| {
                if (self.waiting[(self.waiting_head + offset) % waiting_max].user_id == user_id) return true;
            }
            return false;
        }

        pub fn running(self: *const Self) u32 {
            var count: u32 = 0;
            for (&self.slots) |*slot| count += @intFromBool(slot.phase != .free);
            assert(count <= running_max);
            return count;
        }

        /// Starts waiting jobs in free slots, and tries again each action that couldn't go.
        pub fn tick(self: *Self, now: u64, wall: i64) void {
            assert(self.waiting_len <= waiting_max);
            for (&self.slots, 0..) |*slot, index| {
                if (slot.phase == .free and self.waiting_len > 0) {
                    const next = self.waiting[self.waiting_head];
                    self.waiting_head = @intCast((@as(u32, self.waiting_head) + 1) % waiting_max);
                    self.waiting_len -= 1;
                    slot.* = .{ .phase = .plan, .character_id = next.character_id, .user_id = next.user_id };
                    self.counts.started += 1;
                }
                if (slot.phase != .free and !slot.submitted) self.advance(@intCast(index), now, wall);
            }
            self.startSweeps(now, wall);
            assert(self.running() <= running_max);
        }

        /// Sends the slot's action; one that can't go now stays for the next tick.
        fn advance(self: *Self, index: u8, now: u64, wall: i64) void {
            const slot = &self.slots[index];
            assert(slot.phase != .free and !slot.submitted);
            switch (slot.phase) {
                .free => unreachable,
                .plan => self.submit(index, .{ .plan = .{ .character_id = slot.character_id, .user_id = slot.user_id, .out = &slot.planned } }, now),
                .refresh => self.startRefresh(index),
                .save_token => self.submit(index, .{ .refreshed = .{
                    .character_id = slot.character_id,
                    .sealed = &slot.sealed,
                    .stored_at_us = slot.planned.stored_at_us,
                } }, now),
                .forget => self.submit(index, .{ .forget = .{ .character_id = slot.character_id, .stored_at_us = slot.planned.stored_at_us } }, now),
                .ask => self.ask(index, now, wall),
                .store_part => self.submit(index, slot.job, now),
                .inventory => self.walkStep(index, now, wall),
                .planets => self.coloniesStep(index, now, wall),
                .contracts => self.contractsStep(index, now, wall),
                .projects => self.projectsStep(index, now, wall),
                .dens => self.densStep(index, now, wall),
                .fleet => self.fleetStep(index, now, wall),
            }
        }

        fn submit(self: *Self, index: u8, job: Job, now: u64) void {
            const slot = &self.slots[index];
            assert(!slot.submitted);
            self.store.submit(index, job, now) catch |err| switch (err) {
                error.Busy => return,
            };
            slot.submitted = true;
            assert(slot.phase != .free);
        }

        fn startRefresh(self: *Self, index: u8) void {
            const slot = &self.slots[index];
            assert(slot.phase == .refresh and slot.access_len == 0);
            _ = self.refresher.start(refreshTag(index), slot.character_id, slot.planned.stored(), slot.planned.stored_at_us) catch |err| switch (err) {
                error.Busy, error.PoolFull, error.InFlight => return,
                else => return self.end(index, .token_unreadable),
            };
            slot.submitted = true;
            // The sealed token went into the request; the slot needs only its time now.
            slot.planned.wipe();
        }

        /// A store job ended: its row count, or a failure.
        pub fn onStored(self: *Self, index: u8, result: StoreError!u32, now: u64, wall: i64) void {
            assert(index < running_max);
            const slot = &self.slots[index];
            assert(slot.phase != .free and slot.submitted);
            slot.submitted = false;
            if (slot.phase == .inventory) {
                slot.walk.onStored(result catch null);
                return self.walkStep(index, now, wall);
            }
            if (slot.phase == .planets) {
                slot.colonies.onStored(result catch null);
                return self.coloniesStep(index, now, wall);
            }
            if (slot.phase == .contracts) {
                slot.contract_walk.onStored(result catch null);
                return self.contractsStep(index, now, wall);
            }
            if (slot.phase == .projects) {
                slot.project_walk.onStored(result catch null);
                return self.projectsStep(index, now, wall);
            }
            if (slot.phase == .dens) {
                slot.den_walk.onStored(result catch null);
                return self.densStep(index, now, wall);
            }
            if (slot.phase == .fleet) {
                slot.fleet_walk.onStored(result catch null);
                return self.fleetStep(index, now, wall);
            }
            const rows = result catch {
                switch (slot.phase) {
                    .store_part => {
                        self.counts.failed[@backingInt(slot.part)] += 1;
                        return self.nextPart(index, now, wall);
                    },
                    else => return self.end(index, .store_failed),
                }
            };
            switch (slot.phase) {
                .plan => if (rows == 0) self.end(index, .gone) else self.planned(index, wall),
                .save_token => {
                    if (rows == 0) return self.end(index, .token_changed);
                    if (slot.access_len == 0) return self.end(index, .access_unverifiable);
                    slot.phase = .ask;
                    slot.part = .skills;
                    self.ask(index, now, wall);
                },
                .forget => self.end(index, .grant_refused),
                .store_part => {
                    if (rows == 0) return self.end(index, .gone);
                    self.countStored(slot);
                    self.nextPart(index, now, wall);
                },
                .free, .refresh, .ask, .inventory, .planets, .contracts, .projects, .dens, .fleet => unreachable,
            }
        }

        fn countStored(self: *Self, slot: *const Slot) void {
            assert(slot.phase == .store_part);
            const at = @backingInt(slot.part);
            switch (slot.job) {
                .unchanged => self.counts.unchanged[at] += 1,
                .refused => self.counts.refused[at] += 1,
                else => self.counts.stored[at] += 1,
            }
        }

        /// The plan is in: which parts are wanted and due decides whether to refresh.
        fn planned(self: *Self, index: u8, wall: i64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .plan);
            var due: u16 = 0;
            for (parts.all) |part| {
                const row = &slot.planned.parts[@backingInt(part)];
                // A sweep's job reads only its part; a pilot's, all but last time in game.
                if (slot.sweep) {
                    if (part != slot.sweep_part) continue;
                } else if (isSweepOnly(part)) continue;
                const ticked = (slot.planned.ticked & (@as(u64, 1) << part.feature())) != 0;
                if (parts.wanted(part, ticked, slot.planned.scopes) and parts.due(part, row.stored, wall)) {
                    due |= @as(u16, 1) << @intCast(@backingInt(part));
                }
            }
            slot.due = due;
            if (due == 0) return self.end(index, .nothing_due);
            slot.phase = .refresh;
            self.startRefresh(index);
        }

        /// The outgoing pool ended a request under `tag`; returns false when it isn't one of
        /// the jobs' refreshes.
        pub fn onFetched(self: *Self, tag: u64, fetched: tls.FetchError!u32, now: u64, wall: i64) bool {
            if (!isRefreshTag(tag)) return false;
            const at = self.refresher.finish(tag, fetched, wall) orelse return false;
            const index: u8 = @intCast(tag - refresh_tag_base);
            const slot = &self.slots[index];
            assert(slot.phase == .refresh and slot.submitted);
            slot.submitted = false;
            const result = self.refresher.result(at);
            assert(result.character_id == slot.character_id);
            switch (result.outcome) {
                .refreshed => {
                    slot.sealed = result.sealed.?.*;
                    @memcpy(slot.access[0..result.access.len], result.access);
                    slot.access_len = @intCast(result.access.len);
                    slot.phase = .save_token;
                },
                .refused => slot.phase = .forget,
                .failed => {},
            }
            self.refresher.release(at);
            if (result.outcome == .failed) {
                self.end(index, .refresh_failed);
            } else {
                self.advance(index, now, wall);
            }
            return true;
        }

        /// Asks for the slot's part, or the next due one; ends the job when none is left.
        /// A part the queue refuses for good is counted as failed and the next due one is
        /// tried, each part at most once.
        fn ask(self: *Self, index: u8, now: u64, wall: i64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .ask and slot.access_len > 0);
            assert(!slot.submitted);
            var at: u8 = @backingInt(slot.part);
            while (at < parts.all.len) : (at += 1) {
                if (slot.due & (@as(u16, 1) << @intCast(at)) == 0) continue;
                const part: Part = @fromBackingInt(@intCast(at));
                slot.part = part;
                if (part == .corp_projects) {
                    slot.phase = .projects;
                    slot.project_walk.start(slot.character_id, slot.user_id, if (slot.sweep) .background else .live);
                    return self.projectsStep(index, now, wall);
                }
                if (part == .contracts or part == .corp_contracts) {
                    slot.phase = .contracts;
                    slot.contract_walk.start(slot.character_id, slot.user_id, part == .corp_contracts, if (slot.sweep) .background else .live);
                    return self.contractsStep(index, now, wall);
                }
                if (part == .fleet) {
                    // A commander waits on the page: always the live lane.
                    slot.phase = .fleet;
                    slot.fleet_walk.start(slot.character_id, .live);
                    return self.fleetStep(index, now, wall);
                }
                if (part == .dens) {
                    slot.phase = .dens;
                    slot.den_walk.start(slot.character_id, slot.user_id, if (slot.sweep) .background else .live);
                    return self.densStep(index, now, wall);
                }
                if (part == .planets) {
                    slot.phase = .planets;
                    slot.colonies.start(slot.character_id, slot.user_id, if (slot.sweep) .background else .live);
                    return self.coloniesStep(index, now, wall);
                }
                if (part == .inventory) {
                    slot.phase = .inventory;
                    slot.walk.start(slot.character_id, slot.user_id, if (slot.sweep) .background else .live);
                    slot.walk_action = .wait;
                    return self.walkStep(index, now, wall);
                }
                const row = &slot.planned.parts[at];
                const esi_request: queue.Request = .{
                    .tag = esiTag(index),
                    .lane = if (slot.sweep) .background else .live,
                    .params = .{ .route = part.routeOf(), .subject = slot.character_id, .token = slot.access[0..slot.access_len], .etag = row.etagSlice() },
                    .stored = .{ .expires = if (row.stored.read_at == null) 0 else row.stored.expires_at, .wall = wall },
                };
                slot.ticket = self.esi.enqueue(esi_request, now) catch |err| switch (err) {
                    error.QueueFull => return,
                    else => {
                        self.counts.failed[at] += 1;
                        continue;
                    },
                };
                slot.submitted = true;
                self.counts.asked[at] += 1;
                return;
            }
            self.end(index, .done);
        }

        fn nextPart(self: *Self, index: u8, now: u64, wall: i64) void {
            const slot = &self.slots[index];
            assert(!slot.submitted);
            const at = @backingInt(slot.part) + 1;
            slot.phase = .ask;
            if (at == parts.all.len) return self.end(index, .done);
            slot.part = @fromBackingInt(@intCast(at));
            self.ask(index, now, wall);
        }

        /// An ESI answer under one of the jobs' tags.
        pub fn onAnswer(self: *Self, answer: queue.Answer, now: u64, wall: i64) void {
            assert(answer.tag >= esi_tag_base and answer.tag < esi_tag_base + running_max);
            const index: u8 = @intCast(answer.tag - esi_tag_base);
            const slot = &self.slots[index];
            assert((slot.phase == .ask or slot.phase == .inventory or slot.phase == .planets or slot.phase == .contracts or slot.phase == .projects or slot.phase == .dens or slot.phase == .fleet) and slot.submitted);
            assert(std.meta.eql(slot.ticket, answer.ticket));
            slot.submitted = false;
            if (slot.phase == .inventory) {
                if (answer.result) |*response| {
                    // The walk parses the body into the slot: the queue's buffer can go.
                    slot.walk.onAnswer(response, wall);
                    self.esi.release(answer.ticket);
                } else |err| slot.walk.onAnswer(err, wall);
                return self.walkStep(index, now, wall);
            }
            if (slot.phase == .projects) {
                if (answer.result) |*response| {
                    // The walk parses the page into the slot: the queue's buffer can go.
                    slot.project_walk.onAnswer(response, wall);
                    self.esi.release(answer.ticket);
                } else |err| slot.project_walk.onAnswer(err, wall);
                return self.projectsStep(index, now, wall);
            }
            if (slot.phase == .contracts) {
                if (answer.result) |*response| {
                    // The walk parses the page into the slot: the queue's buffer can go.
                    slot.contract_walk.onAnswer(response, wall);
                    self.esi.release(answer.ticket);
                } else |err| slot.contract_walk.onAnswer(err, wall);
                return self.contractsStep(index, now, wall);
            }
            if (slot.phase == .dens) {
                if (answer.result) |*response| {
                    // The walk parses the body into the slot: the queue's buffer can go.
                    slot.den_walk.onAnswer(response, wall);
                    self.esi.release(answer.ticket);
                } else |err| slot.den_walk.onAnswer(err, wall);
                return self.densStep(index, now, wall);
            }
            if (slot.phase == .fleet) {
                if (answer.result) |*response| {
                    // The walk parses the body into the slot: the queue's buffer can go.
                    slot.fleet_walk.onAnswer(response);
                    self.esi.release(answer.ticket);
                } else |err| slot.fleet_walk.onAnswer(err);
                return self.fleetStep(index, now, wall);
            }
            if (slot.phase == .planets) {
                if (answer.result) |*response| {
                    // The walk parses the body into the slot: the queue's buffer can go.
                    slot.colonies.onAnswer(response, wall);
                    self.esi.release(answer.ticket);
                } else |err| slot.colonies.onAnswer(err, wall);
                return self.coloniesStep(index, now, wall);
            }
            const response = answer.result catch {
                self.counts.failed[@backingInt(slot.part)] += 1;
                return self.nextPart(index, now, wall);
            };
            const job = self.read(slot, response, wall);
            // The body is parsed into the slot: the queue's buffer can go.
            self.esi.release(answer.ticket);
            slot.job = job orelse {
                self.counts.failed[@backingInt(slot.part)] += 1;
                return self.nextPart(index, now, wall);
            };
            slot.phase = .store_part;
            self.advance(index, now, wall);
        }

        /// The store job for an answer, or null when it keeps what was stored.
        fn read(self: *Self, slot: *Slot, response: answer_reader.Response, wall: i64) ?Job {
            _ = self;
            assert(slot.phase == .ask);
            const id = slot.character_id;
            const part = slot.part;
            const expires = cache.expiresAt(response.headers.expires, wall);
            switch (response.status) {
                200 => {},
                304 => return .{ .unchanged = .{ .character_id = id, .part = part, .expires = expires } },
                401, 403 => return .{ .refused = .{ .character_id = id, .user_id = slot.user_id, .part = part } },
                else => return null,
            }
            slot.etag_len = 0;
            if (response.headers.etag) |etag| {
                // An ETag the client couldn't send back isn't kept.
                if (route.check(.{ .route = part.routeOf(), .subject = id, .token = "t", .etag = etag })) |_| {
                    @memcpy(slot.etag[0..etag.len], etag);
                    slot.etag_len = @intCast(etag.len);
                } else |_| {}
            }
            const meta: Meta = .{ .character_id = id, .user_id = slot.user_id, .etag = if (slot.etag_len == 0) null else slot.etag[0..slot.etag_len], .expires = expires };
            return parse(slot, part, meta, response.body, wall) catch null;
        }

        fn parse(slot: *Slot, part: Part, meta: Meta, body: []const u8, wall: i64) parts.ParseError!Job {
            assert(meta.character_id == slot.character_id);
            assert(slot.phase == .ask);
            switch (part) {
                .skills => {
                    slot.data = .{ .skills = undefined };
                    const summary = try parts.parseSkills(body, &slot.data.skills);
                    return .{ .skills = .{ .meta = meta, .summary = summary, .list = slot.data.skills[0..summary.count] } };
                },
                .skillqueue => {
                    slot.data = .{ .queue = undefined };
                    const count = try parts.parseQueue(body, &slot.data.queue);
                    return .{ .queue = .{ .meta = meta, .list = slot.data.queue[0..count] } };
                },
                .location => return .{ .location = .{ .meta = meta, .location = try parts.parseLocation(body) } },
                .ship => {
                    slot.data = .{ .ship = undefined };
                    try parts.parseShip(body, &slot.data.ship);
                    return .{ .ship = .{ .meta = meta, .ship = &slot.data.ship } };
                },
                .wallet => return .{ .wallet = .{ .meta = meta, .cents = try parts.parseWallet(body) } },
                .attributes => return .{ .attributes = .{ .meta = meta, .read = try parts.parseAttributes(body) } },
                .online => return onlineResult(meta, try parts.parseOnline(body), wall),
                .industry_jobs => {
                    slot.data = .{ .jobs = undefined };
                    // Any refusal is the answer's syntax to the caller, which keeps what was
                    // stored either way.
                    const count = industry_jobs.parseJobs(body, &slot.data.jobs) catch return error.AnswerSyntax;
                    return .{ .jobs = .{ .meta = meta, .list = slot.data.jobs[0..count] } };
                },
                // Read by their walks, never as one answer.
                .inventory, .planets, .contracts, .corp_contracts, .corp_projects, .dens, .fleet => unreachable,
            }
        }

        /// Sends the inventory walk's next action; one that can't go now stays for the next
        /// tick. An ask the queue refuses for good is the walk's to handle, so a few passes
        /// may be needed: it then ends or turns to a store.
        fn walkStep(self: *Self, index: u8, now: u64, wall: i64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .inventory and !slot.submitted);
            assert(slot.access_len > 0);
            var passes: u8 = 0;
            while (passes < 3) : (passes += 1) {
                if (!slot.walk.running()) return self.walkEnded(index);
                if (!slot.walk.out) slot.walk_action = slot.walk.next(wall);
                switch (slot.walk_action) {
                    .wait => return,
                    .store => |job| return self.submit(index, .{ .inventory = job }, now),
                    .ask => |walk_ask| {
                        slot.ticket = self.esi.enqueue(.{
                            .tag = esiTag(index),
                            .lane = walk_ask.lane,
                            .params = .{ .route = walk_ask.route, .subject = slot.character_id, .structure = walk_ask.structure, .page = walk_ask.page, .items = walk_ask.items, .token = slot.access[0..slot.access_len] },
                            .stored = .{ .expires = 0, .wall = wall },
                        }, now) catch |err| switch (err) {
                            error.QueueFull => return,
                            else => {
                                slot.walk.onRefusedAsk();
                                continue;
                            },
                        };
                        slot.submitted = true;
                        self.counts.asked[@backingInt(Part.inventory)] += 1;
                        return;
                    },
                }
            } else unreachable;
        }

        /// The inventory read ended: count it. It is the last part, so the job is done.
        fn walkEnded(self: *Self, index: u8) void {
            const slot = &self.slots[index];
            assert(slot.phase == .inventory and !slot.walk.running());
            assert(slot.part == .inventory);
            const at = @backingInt(Part.inventory);
            switch (slot.walk.result) {
                .switched => self.counts.stored[at] += 1,
                .refused => self.counts.refused[at] += 1,
                .stopped, .store_failed => self.counts.failed[at] += 1,
                .gone => return self.end(index, .gone),
            }
            self.end(index, .done);
        }

        /// Sends the planets walk's next action; one that can't go now stays for the next
        /// tick. An ask the queue refuses for good stops the walk, which then turns to a
        /// store, so two passes are enough.
        fn coloniesStep(self: *Self, index: u8, now: u64, wall: i64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .planets and !slot.submitted);
            assert(slot.access_len > 0);
            var passes: u8 = 0;
            while (passes < 2) : (passes += 1) {
                if (!slot.colonies.running()) return self.coloniesEnded(index);
                if (!slot.colonies.out) slot.colonies_action = slot.colonies.next();
                switch (slot.colonies_action) {
                    .store => |job| return self.submit(index, .{ .planets = job }, now),
                    .ask => |colony_ask| {
                        slot.ticket = self.esi.enqueue(.{
                            .tag = esiTag(index),
                            .lane = colony_ask.lane,
                            .params = .{ .route = colony_ask.route, .subject = slot.character_id, .planet = colony_ask.planet, .token = slot.access[0..slot.access_len] },
                            .stored = .{ .expires = 0, .wall = wall },
                        }, now) catch |err| switch (err) {
                            error.QueueFull => return,
                            else => {
                                slot.colonies.onRefusedAsk();
                                continue;
                            },
                        };
                        slot.submitted = true;
                        self.counts.asked[@backingInt(Part.planets)] += 1;
                        return;
                    },
                }
            } else unreachable;
        }

        /// The planets read ended: count it, then on to the next due part at the next tick
        /// (`advance` asks for it), never from here, so no call goes round in a circle.
        fn coloniesEnded(self: *Self, index: u8) void {
            const slot = &self.slots[index];
            assert(slot.phase == .planets and !slot.colonies.running());
            assert(slot.part == .planets and !slot.submitted);
            const at = @backingInt(Part.planets);
            switch (slot.colonies.result) {
                .switched => self.counts.stored[at] += 1,
                .refused => self.counts.refused[at] += 1,
                .stopped, .store_failed => self.counts.failed[at] += 1,
                .gone => return self.end(index, .gone),
            }
            // Planets is never the last part: inventory comes after it.
            slot.phase = .ask;
            slot.part = @fromBackingInt(at + 1);
        }

        /// Sends the contracts walk's next action; one that can't go now stays for the next
        /// tick. An ask the queue refuses for good stops the walk, which then turns to a
        /// store, so three passes are enough.
        fn contractsStep(self: *Self, index: u8, now: u64, wall: i64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .contracts and !slot.submitted);
            assert(slot.access_len > 0);
            var passes: u8 = 0;
            while (passes < 3) : (passes += 1) {
                if (!slot.contract_walk.running()) return self.contractsEnded(index);
                if (!slot.contract_walk.out) slot.contract_action = slot.contract_walk.next(wall);
                switch (slot.contract_action) {
                    .wait => return,
                    .store => |job| return self.submit(index, .{ .contracts = job }, now),
                    .ask => |page_ask| {
                        slot.ticket = self.esi.enqueue(.{
                            .tag = esiTag(index),
                            .lane = page_ask.lane,
                            .params = .{ .route = page_ask.route, .subject = page_ask.subject, .page = page_ask.page, .token = slot.access[0..slot.access_len] },
                            .stored = .{ .expires = 0, .wall = wall },
                        }, now) catch |err| switch (err) {
                            error.QueueFull => return,
                            else => {
                                slot.contract_walk.onRefusedAsk();
                                continue;
                            },
                        };
                        slot.submitted = true;
                        self.counts.asked[@backingInt(slot.part)] += 1;
                        return;
                    },
                }
            } else unreachable;
        }

        /// The contracts read ended: count it, then on to the next due part at the next
        /// tick (`advance` asks for it), never from here, so no call goes round in a circle.
        fn contractsEnded(self: *Self, index: u8) void {
            const slot = &self.slots[index];
            assert(slot.phase == .contracts and !slot.contract_walk.running());
            assert((slot.part == .contracts or slot.part == .corp_contracts) and !slot.submitted);
            const at = @backingInt(slot.part);
            switch (slot.contract_walk.result) {
                .switched => self.counts.stored[at] += 1,
                .refused => self.counts.refused[at] += 1,
                .stopped, .store_failed => self.counts.failed[at] += 1,
                .gone => return self.end(index, .gone),
            }
            // A contracts list is never the last part: planets and inventory come after.
            slot.phase = .ask;
            slot.part = @fromBackingInt(at + 1);
        }

        /// Sends the projects walk's next action; one that can't go now stays for the next
        /// tick. An ask the queue refuses for good is skipped or stops the walk, which then
        /// turns to a store or another ask, so a few passes are enough: a detail refused
        /// leads to the next detail, at most `details_max` of them, then a store.
        fn projectsStep(self: *Self, index: u8, now: u64, wall: i64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .projects and !slot.submitted);
            assert(slot.access_len > 0);
            var passes: u32 = 0;
            while (passes < projects_mod.details_max + 3) : (passes += 1) {
                if (!slot.project_walk.running()) return self.projectsEnded(index);
                if (!slot.project_walk.out) slot.project_action = slot.project_walk.next();
                switch (slot.project_action) {
                    .store => |job| return self.submit(index, .{ .projects = job }, now),
                    .ask => |a| {
                        slot.ticket = self.esi.enqueue(.{
                            .tag = esiTag(index),
                            .lane = a.lane,
                            .params = .{ .route = a.route, .subject = a.subject, .cursor = a.cursor, .project = a.project, .token = slot.access[0..slot.access_len] },
                            .stored = .{ .expires = 0, .wall = wall },
                        }, now) catch |err| switch (err) {
                            error.QueueFull => return,
                            else => {
                                slot.project_walk.onRefusedAsk();
                                continue;
                            },
                        };
                        slot.submitted = true;
                        self.counts.asked[@backingInt(slot.part)] += 1;
                        return;
                    },
                }
            } else unreachable;
        }

        /// The projects read ended: count it, then on to the next due part at the next
        /// tick, as a contracts read does.
        fn projectsEnded(self: *Self, index: u8) void {
            const slot = &self.slots[index];
            assert(slot.phase == .projects and !slot.project_walk.running());
            assert(slot.part == .corp_projects and !slot.submitted);
            const at = @backingInt(slot.part);
            switch (slot.project_walk.result) {
                .switched => self.counts.stored[at] += 1,
                .refused => self.counts.refused[at] += 1,
                .stopped, .store_failed => self.counts.failed[at] += 1,
                .gone => return self.end(index, .gone),
            }
            // The projects are never the last part: planets and inventory come after.
            slot.phase = .ask;
            slot.part = @fromBackingInt(at + 1);
        }

        /// Sends the dens walk's next action; one that can't go now stays for the next tick.
        /// An ask the queue refuses for good is skipped or stops the walk, which then turns
        /// to a store or another ask: a detail refused leads to the next detail, at most
        /// `details_max` dens and `operations_max` operations of them, then a store.
        fn densStep(self: *Self, index: u8, now: u64, wall: i64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .dens and !slot.submitted);
            assert(slot.access_len > 0);
            var passes: u32 = 0;
            while (passes < @as(u32, dens_mod.details_max) + dens_mod.operations_max + 3) : (passes += 1) {
                if (!slot.den_walk.running()) return self.densEnded(index);
                if (!slot.den_walk.out) slot.den_action = slot.den_walk.next();
                switch (slot.den_action) {
                    .store => |job| return self.submit(index, .{ .dens = job }, now),
                    .ask => |a| {
                        slot.ticket = self.esi.enqueue(.{
                            .tag = esiTag(index),
                            .lane = a.lane,
                            .params = .{ .route = a.route, .subject = slot.character_id, .structure = a.den, .project = a.operation, .token = slot.access[0..slot.access_len] },
                            .stored = .{ .expires = 0, .wall = wall },
                        }, now) catch |err| switch (err) {
                            error.QueueFull => return,
                            else => {
                                slot.den_walk.onRefusedAsk();
                                continue;
                            },
                        };
                        slot.submitted = true;
                        self.counts.asked[@backingInt(slot.part)] += 1;
                        return;
                    },
                }
            } else unreachable;
        }

        /// The dens read ended: count it, then on to the next due part at the next tick, as
        /// a projects read does.
        fn densEnded(self: *Self, index: u8) void {
            const slot = &self.slots[index];
            assert(slot.phase == .dens and !slot.den_walk.running());
            assert(slot.part == .dens and !slot.submitted);
            const at = @backingInt(slot.part);
            switch (slot.den_walk.result) {
                .switched => self.counts.stored[at] += 1,
                .refused => self.counts.refused[at] += 1,
                .stopped, .store_failed => self.counts.failed[at] += 1,
                .gone => return self.end(index, .gone),
            }
            // The dens are never the last part: planets and inventory come after.
            slot.phase = .ask;
            slot.part = @fromBackingInt(at + 1);
        }

        /// Sends the fleet walk's next action; one that can't go now stays for the next
        /// tick. An ask the queue refuses for good ends the read as EVE not answering.
        fn fleetStep(self: *Self, index: u8, now: u64, wall: i64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .fleet and !slot.submitted);
            assert(slot.access_len > 0);
            // Two asks and one store, each refused at most once.
            var passes: u32 = 0;
            while (passes < 4) : (passes += 1) {
                if (!slot.fleet_walk.running()) return self.fleetEnded(index);
                if (!slot.fleet_walk.out) slot.fleet_action = slot.fleet_walk.next();
                switch (slot.fleet_action) {
                    .store => |job| {
                        var stamped = job;
                        stamped.wall = wall;
                        return self.submit(index, .{ .fleet = stamped }, now);
                    },
                    .ask => |a| {
                        slot.ticket = self.esi.enqueue(.{
                            .tag = esiTag(index),
                            .lane = a.lane,
                            .params = .{ .route = a.route, .subject = slot.character_id, .structure = a.fleet_id, .token = slot.access[0..slot.access_len] },
                            .stored = .{ .expires = 0, .wall = wall },
                        }, now) catch |err| switch (err) {
                            error.QueueFull => return,
                            else => {
                                slot.fleet_walk.onRefusedAsk();
                                continue;
                            },
                        };
                        slot.submitted = true;
                        self.counts.asked[@backingInt(slot.part)] += 1;
                        return;
                    },
                }
            } else unreachable;
        }

        /// The fleet read ended: count it, then on to the next due part at the next tick.
        fn fleetEnded(self: *Self, index: u8) void {
            const slot = &self.slots[index];
            assert(slot.phase == .fleet and !slot.fleet_walk.running());
            assert(slot.part == .fleet and !slot.submitted);
            const at = @backingInt(slot.part);
            switch (slot.fleet_walk.result) {
                .stored => self.counts.stored[at] += 1,
                .store_failed => self.counts.failed[at] += 1,
            }
            // The fleet is never the last part: the sweeps' and the walks' come after.
            slot.phase = .ask;
            slot.part = @fromBackingInt(at + 1);
        }

        /// Ends the slot's job: wipes every secret it held and frees it.
        fn end(self: *Self, index: u8, outcome: Outcome) void {
            const slot = &self.slots[index];
            assert(slot.phase != .free and !slot.submitted);
            self.counts.ended[@backingInt(outcome)] += 1;
            std.crypto.secureZero(u8, &slot.access);
            std.crypto.secureZero(u8, std.mem.asBytes(&slot.sealed));
            slot.planned.wipe();
            const again = slot.again;
            const character_id = slot.character_id;
            const user_id = slot.user_id;
            slot.access_len = 0;
            slot.phase = .free;
            slot.character_id = 0;
            slot.user_id = 0;
            slot.sweep = false;
            slot.sweep_part = .online;
            slot.again = false;
            assert(self.running() < running_max);
            // The ask that came while it ran gets a job of its own, planned now. A full
            // queue drops it, as it refuses any request: the ask then ends unanswered.
            if (again) _ = self.request(character_id, user_id) catch |err| switch (err) {
                error.QueueFull => {},
                error.CharacterIdInvalid, error.UserIdInvalid => unreachable, // It ran with both.
            };
        }

        /// Checks every slot and count. Tests and the simulator call it.
        pub fn checkInvariants(self: *const Self) void {
            var ended: u64 = 0;
            for (self.counts.ended) |count| ended += count;
            assert(ended + self.running() == self.counts.started);
            assert(self.sweeping() <= sweep_max);
            for (self.sweeps_waiting[0..self.sweeps_waiting_len]) |*next| assert(next.character_id > 0 and isSweepPart(next.part));
            assert(self.counts.sweep_started <= self.counts.started);
            assert(self.counts.started - self.counts.sweep_started + self.waiting_len + self.counts.already + self.counts.refused_full == self.counts.requested);
            for (&self.slots, 0..) |*slot, at| {
                if (slot.phase == .free) {
                    assert(slot.access_len == 0 and !slot.submitted and !slot.sweep);
                    assert(std.mem.allEqual(u8, &slot.access, 0));
                    continue;
                }
                // One job a character.
                for (self.slots[at + 1 ..]) |*other| assert(other.phase == .free or other.character_id != slot.character_id);
                if (slot.phase == .ask or slot.phase == .store_part or slot.phase == .inventory or slot.phase == .planets or slot.phase == .contracts or slot.phase == .projects or slot.phase == .dens) assert(slot.access_len > 0);
                if (slot.phase == .dens) assert(slot.den_walk.running() and slot.part == .dens);
                if (slot.phase == .projects) assert(slot.project_walk.running() and slot.part == .corp_projects);
                if (slot.phase == .contracts) assert(slot.contract_walk.running() and (slot.part == .contracts or slot.part == .corp_contracts));
                if (slot.phase == .inventory) assert(slot.walk.running() and slot.part == .inventory);
                if (slot.phase == .planets) assert(slot.colonies.running() and slot.part == .planets);
                if (slot.phase == .plan or slot.phase == .refresh) assert(slot.access_len == 0);
            }
        }
    };
}

test "character reads: an online answer is due again in half an hour, an offline one in an hour" {
    const meta: Meta = .{ .character_id = 7, .user_id = 3, .etag = null, .expires = 0 };
    const now: i64 = 1_800_000_000;
    const on = onlineResult(meta, .{ .online = true, .last_login = now - 4000 }, now).online;
    try std.testing.expectEqual(@as(u32, 1800), on.due_s);
    try std.testing.expectEqual(time_in_game.Session{ .start = now - 4000, .end = now - 60 }, on.session.?);
    try std.testing.expectEqual(@as(?i64, now), on.seen);
    const off = onlineResult(meta, .{ .online = false, .last_login = now - 4000, .last_logout = now - 100 }, now).online;
    try std.testing.expectEqual(@as(u32, 3600), off.due_s);
    try std.testing.expectEqual(time_in_game.Session{ .start = now - 4000, .end = now - 100 }, off.session.?);
    // No logout: the session is unknown, and the time is kept still.
    const unknown = onlineResult(meta, .{ .online = false, .last_login = now - 4000 }, now).online;
    try std.testing.expectEqual(@as(?time_in_game.Session, null), unknown.session);
    try std.testing.expectEqual(@as(?i64, now - 4000), unknown.seen);
}
