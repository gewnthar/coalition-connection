//! One inventory read, step by step (roadmap core 71): a state machine a character's read
//! job (src/esi/character_reads.zig) drives with its own token.
//!
//! Job:
//!   In order: take a new read number; read every page of the assets, then of the
//!   blueprints, through src/esi/pages.zig, storing each page as it comes; ask for the
//!   names of the unpacked ships and containers among the items, `names_ids_max` at a
//!   time, storing each answer; then switch the character to the new read; then ask for the
//!   names of the player structures its items are in (src/esi/structures_store.zig), one
//!   at a time in the background lane, storing each answer. Pages go one at
//!   a time and are asked for without stored ETags: a read is stored whole or not at all,
//!   so a 304 for one page would have nothing to stand for.
//!
//!   A failed page, a reply that can't be read, more than `inventory_pages_max` pages, or
//!   pages that changed under the read, stop it with a noted failure: the shown set stays,
//!   the rows stored so far go at the next read's start, and nothing is asked again for an
//!   hour, or before ESI's Expires. A 401 counts as a failed page, since one access token
//!   may run out on a long read; a 403 marks the read refused until a new grant. A store
//!   that fails ends the read with nothing noted. A names request that fails or is refused only leaves
//!   the rest of the names out: the read is still whole. A store that writes nothing means
//!   the character, its token or its tick went.
//!
//!   A structure's 403 is a refusal, stored as such; it fails nothing. A 404, or an answer
//!   that can't be read, skips that structure alone; any other failure of a structure's
//!   request (ESI down, the error limit, a token run out) leaves it and the rest for the
//!   next read, and a store that
//!   fails after the switch leaves the read switched: it is whole.
//!
//!   The walk never calls the queue or the store: `next` says what to do, and the job
//!   brings back each result exactly once.
//!
//! Inputs:
//!   ESI's answers (untrusted, parsed with named errors); store results; the wall clock.
//!
//! Outputs:
//!   Store jobs, ESI requests, and how the read ended.
//!
//! Limits (src/constants.zig):
//!   inventory_pages_max, inventory_page_rows_max, inventory_names_ids_max,
//!   structure_names_per_read_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const route = @import("route.zig");
const pages = @import("pages.zig");
const answer = @import("answer.zig");
const queue = @import("queue.zig");
const rate = @import("limits.zig");
const inventory = @import("inventory.zig");
const store = @import("inventory_store.zig");
const structures_store = @import("structures_store.zig");

pub const pages_max = constants.inventory_pages_max;
pub const rows_max = inventory.page_rows_max;
pub const names_max = inventory.names_ids_max;
pub const structures_max = structures_store.per_read_max;
/// Names requests one read makes at most: every item of every page, a batch at a time.
pub const names_rounds_max: u32 = (@as(u32, pages_max) * rows_max + names_max - 1) / names_max;

comptime {
    assert(pages_max <= pages.pages_max);
    assert(names_rounds_max >= 1);
}

/// What the store is asked to do. Every result is a row count: 0 means nothing was found
/// or written.
pub const Job = union(enum) {
    /// A new read number, decoded into `out`.
    begin: struct { character_id: u32, user_id: u64, out: *u64 },
    items: struct { character_id: u32, user_id: u64, read: i64, rows: []const inventory.Item },
    blueprints: struct { character_id: u32, user_id: u64, read: i64, rows: []const inventory.Blueprint },
    /// The next items to name, past `after`, decoded into `out`; the count is the result.
    wanted: struct { character_id: u32, read: i64, after: u64, out: *[store.wanted_max]u64 },
    names: struct { character_id: u32, user_id: u64, read: i64, rows: []const inventory.Name },
    switch_read: struct { character_id: u32, user_id: u64, read: i64, expires: i64 },
    /// The structures to name after the switch, decoded into `out`; the count is the result.
    structures: struct { character_id: u32, read: i64, out: *[structures_max]u64 },
    /// One structure's answer: its name and system, or a refusal (`name` empty, system 0).
    structure: struct { character_id: u32, user_id: u64, structure_id: u64, name: []const u8, system_id: u32 },
    stop: struct { character_id: u32, user_id: u64, read: i64, failure: store.Failure, expires: i64 },
    /// A 401 or 403: the read is refused until a new grant.
    refused: struct { character_id: u32, user_id: u64 },
};

/// How a read ended.
pub const Result = enum(u8) {
    /// Whole, and shown from now.
    switched,
    /// Given up with a noted failure.
    stopped,
    /// Refused by ESI: marked so until a new grant.
    refused,
    /// A store failed.
    store_failed,
    /// The character, its token or its tick went.
    gone,
};

pub const Ask = struct {
    route: route.Route,
    lane: rate.Lane,
    /// 0 for the names and structure routes.
    page: u16,
    items: []const u64,
    /// The structure route's structure; 0 for the others.
    structure: u64 = 0,
};

pub const Action = union(enum) {
    store: Job,
    ask: Ask,
    /// Nothing can go now.
    wait,
};

const Step = enum(u8) { begin, assets, blueprints, wanted, names, store_names, switch_read, structures, structure, store_structure, stop, refused, done };

const Data = union {
    items: [rows_max]inventory.Item,
    blueprints: [rows_max]inventory.Blueprint,
    names: [names_max]inventory.Name,
    structure: inventory.Structure,
};

pub const Walk = struct {
    character_id: u32 = 0,
    user_id: u64 = 0,
    lane: rate.Lane = .background,
    step: Step = .done,
    result: Result = .gone,
    /// An action is out: its result is awaited.
    out: bool = false,
    read: u64 = 0,
    reader: pages.Read = undefined,
    asked: pages.Ask = undefined,
    /// Rows parsed from the last page or names answer, waiting for their store.
    rows: u32 = 0,
    pending: bool = false,
    /// The last page is parsed: the step ends once it is stored.
    last: bool = false,
    /// The latest Expires of the read's pages, Unix seconds.
    expires: i64 = 0,
    failure: store.Failure = .changed,
    /// Names: the last item asked about, the batch, and the rounds so far.
    after: u64 = 0,
    wanted_count: u32 = 0,
    rounds: u32 = 0,
    wanted: [store.wanted_max]u64 = undefined,
    /// Structures: the batch, how many it holds, and the one asked about now.
    structure_ids: [structures_max]u64 = undefined,
    structures_count: u8 = 0,
    structure_at: u8 = 0,
    /// The structure's answer was a 403: a refusal is stored.
    structure_refused: bool = false,
    data: Data = undefined,

    /// Starts a read of `character_id`'s inventory, its first page in `lane`.
    pub fn start(walk: *Walk, character_id: u32, user_id: u64, lane: rate.Lane) void {
        assert(character_id >= 1 and character_id <= route.id_max);
        assert(user_id >= 1);
        walk.character_id = character_id;
        walk.user_id = user_id;
        walk.lane = lane;
        walk.step = .begin;
        walk.out = false;
        walk.read = 0;
        walk.pending = false;
        walk.last = false;
        walk.expires = 0;
        walk.after = 0;
        walk.wanted_count = 0;
        walk.rounds = 0;
        walk.structures_count = 0;
        walk.structure_at = 0;
        assert(walk.running());
    }

    pub fn running(walk: *const Walk) bool {
        assert(walk.rounds <= names_rounds_max);
        assert(walk.step != .done or !walk.out);
        assert(walk.structure_at <= walk.structures_count and walk.structures_count <= structures_max);
        return walk.step != .done;
    }

    fn readNumber(walk: *const Walk) i64 {
        assert(walk.step != .begin);
        assert(walk.read >= 1 and walk.read <= std.math.maxInt(i64));
        return @intCast(walk.read);
    }

    /// What to do now, at `wall` (Unix seconds).
    pub fn next(walk: *Walk, wall: i64) Action {
        assert(walk.running());
        assert(!walk.out);
        const id = walk.character_id;
        const user = walk.user_id;
        const action: Action = switch (walk.step) {
            .begin => .{ .store = .{ .begin = .{ .character_id = id, .user_id = user, .out = &walk.read } } },
            .assets, .blueprints => walk.nextPage(wall),
            .wanted => .{ .store = .{ .wanted = .{ .character_id = id, .read = walk.readNumber(), .after = walk.after, .out = &walk.wanted } } },
            .names => .{ .ask = .{ .route = .asset_names, .lane = walk.lane, .page = 0, .items = walk.wanted[0..walk.wanted_count] } },
            .store_names => .{ .store = .{ .names = .{ .character_id = id, .user_id = user, .read = walk.readNumber(), .rows = walk.data.names[0..walk.rows] } } },
            .switch_read => .{ .store = .{ .switch_read = .{ .character_id = id, .user_id = user, .read = walk.readNumber(), .expires = walk.expires } } },
            .structures => .{ .store = .{ .structures = .{ .character_id = id, .read = walk.readNumber(), .out = &walk.structure_ids } } },
            .structure => .{ .ask = .{ .route = .structure, .lane = .background, .page = 0, .items = &.{}, .structure = walk.structure_ids[walk.structure_at] } },
            .store_structure => walk.keepStructure(),
            .stop => .{ .store = .{ .stop = .{ .character_id = id, .user_id = user, .read = walk.readNumber(), .failure = walk.failure, .expires = walk.expires } } },
            .refused => .{ .store = .{ .refused = .{ .character_id = id, .user_id = user } } },
            .done => unreachable,
        };
        walk.out = action != .wait;
        return action;
    }

    fn nextPage(walk: *Walk, wall: i64) Action {
        assert(walk.step == .assets or walk.step == .blueprints);
        const id = walk.character_id;
        if (walk.pending) {
            const read = walk.readNumber();
            return .{ .store = if (walk.step == .assets)
                .{ .items = .{ .character_id = id, .user_id = walk.user_id, .read = read, .rows = walk.data.items[0..walk.rows] } }
            else
                .{ .blueprints = .{ .character_id = id, .user_id = walk.user_id, .read = read, .rows = walk.data.blueprints[0..walk.rows] } } };
        }
        const asked = walk.reader.next(wall) orelse return .wait;
        assert(asked.page <= pages_max);
        walk.asked = asked;
        return .{ .ask = .{ .route = if (walk.step == .assets) .assets else .blueprints, .lane = asked.lane, .page = asked.page, .items = &.{} } };
    }

    fn keepStructure(walk: *const Walk) Action {
        assert(walk.step == .store_structure);
        assert(walk.structure_at < walk.structures_count);
        const refused = walk.structure_refused;
        return .{ .store = .{ .structure = .{
            .character_id = walk.character_id,
            .user_id = walk.user_id,
            .structure_id = walk.structure_ids[walk.structure_at],
            .name = if (refused) "" else walk.data.structure.slice(),
            .system_id = if (refused) 0 else walk.data.structure.system_id,
        } } };
    }

    /// The ask `next` gave couldn't be queued for good: the read stops as failed, a names
    /// batch is left out, or the structures left wait for the next read.
    pub fn onRefusedAsk(walk: *Walk) void {
        assert(walk.out);
        assert(walk.step == .assets or walk.step == .blueprints or walk.step == .names or walk.step == .structure);
        walk.out = false;
        if (walk.step == .names) return walk.toSwitch();
        if (walk.step == .structure) return walk.finish(.switched);
        _ = walk.reader.onError(walk.asked);
        walk.stop(.failed);
    }

    /// The store job `next` gave ended: its row count, or null when it failed.
    pub fn onStored(walk: *Walk, rows: ?u32) void {
        assert(walk.out and walk.running());
        walk.out = false;
        // After the switch the read is whole: a failed store only leaves the names out.
        const after_switch = walk.step == .structures or walk.step == .store_structure;
        const count = rows orelse return walk.finish(if (after_switch) .switched else .store_failed);
        // Only a batch of names or structures may find nothing; every other store finds
        // its character.
        if (count == 0 and walk.step != .wanted and walk.step != .structures) return walk.finish(.gone);
        switch (walk.step) {
            .begin => {
                assert(walk.read >= 1);
                walk.step = .assets;
                walk.reader = .init(walk.lane, .{});
            },
            .assets, .blueprints => {
                assert(walk.pending);
                walk.pending = false;
                if (walk.last) walk.endPages();
            },
            .wanted => walk.onWanted(count),
            .store_names => walk.afterNames(),
            .switch_read => walk.step = .structures,
            .structures => walk.onStructures(count),
            .store_structure => walk.nextStructure(),
            .stop => walk.finish(.stopped),
            .refused => walk.finish(.refused),
            .names, .structure, .done => unreachable,
        }
    }

    /// A page read ended whole: on to the blueprints, or to the names.
    fn endPages(walk: *Walk) void {
        assert(walk.last and !walk.pending);
        assert(walk.reader.state == .done);
        walk.expires = @max(walk.expires, walk.reader.expires_latest);
        walk.last = false;
        if (walk.step == .assets) {
            walk.step = .blueprints;
            walk.reader = .init(walk.lane, .{});
        } else {
            walk.step = .wanted;
        }
    }

    fn onWanted(walk: *Walk, count: u32) void {
        assert(walk.step == .wanted);
        assert(walk.rounds < names_rounds_max);
        if (count == 0) return walk.toSwitch();
        // A count past the batch, or items out of order, came from a bad row: no names.
        if (count > store.wanted_max) return walk.toSwitch();
        const batch = walk.wanted[0..count];
        for (batch, 0..) |item, index| {
            if (item <= walk.after or (index > 0 and item <= batch[index - 1])) return walk.toSwitch();
        }
        walk.wanted_count = count;
        walk.rounds += 1;
        walk.step = .names;
    }

    /// A names batch is stored or left out: the next batch, or the switch.
    fn afterNames(walk: *Walk) void {
        assert(walk.wanted_count >= 1);
        assert(walk.rounds >= 1);
        const full = walk.wanted_count == store.wanted_max;
        walk.after = walk.wanted[walk.wanted_count - 1];
        walk.wanted_count = 0;
        if (full and walk.rounds < names_rounds_max) {
            walk.step = .wanted;
        } else walk.toSwitch();
    }

    /// The structures to name, `count` of them in `structure_ids`: a count past the batch,
    /// or IDs out of order, came from a bad row, so none is asked about.
    fn onStructures(walk: *Walk, count: u32) void {
        assert(walk.step == .structures);
        assert(walk.read >= 1);
        if (count == 0 or count > structures_max) return walk.finish(.switched);
        const batch = walk.structure_ids[0..count];
        for (batch, 0..) |id, index| {
            if (id > inventory.item_id_max or (index > 0 and id <= batch[index - 1])) return walk.finish(.switched);
        }
        walk.structures_count = @intCast(count);
        walk.structure_at = 0;
        walk.step = .structure;
    }

    /// A structure's answer is stored: the next one, or the read is done.
    fn nextStructure(walk: *Walk) void {
        assert(walk.step == .store_structure);
        assert(walk.structure_at < walk.structures_count);
        walk.structure_at += 1;
        if (walk.structure_at == walk.structures_count) return walk.finish(.switched);
        walk.step = .structure;
    }

    /// A structure's answer: a name to keep, a refusal to keep, or a failure that leaves
    /// this one and the rest for the next read. A name that can't be read skips this one.
    fn onStructure(walk: *Walk, response: queue.AnswerError!*const answer.Response) void {
        assert(walk.step == .structure);
        assert(walk.structure_at < walk.structures_count);
        const got = response catch return walk.finish(.switched);
        if (got.status == 403) {
            walk.structure_refused = true;
            walk.step = .store_structure;
            return;
        }
        // A 404, or a name that can't be read, is about this structure alone: the rest go
        // on, so one that always fails never holds up the others.
        if (got.status == 404) return walk.skipStructure();
        if (got.status != 200) return walk.finish(.switched);
        walk.data = .{ .structure = .{} };
        inventory.parseStructure(got.body, &walk.data.structure) catch return walk.skipStructure();
        walk.structure_refused = false;
        walk.step = .store_structure;
    }

    /// Nothing is kept about this structure, which the next read asks about again: on to
    /// the next one, or the read is done.
    fn skipStructure(walk: *Walk) void {
        assert(walk.step == .structure);
        assert(walk.structure_at < walk.structures_count);
        walk.structure_at += 1;
        if (walk.structure_at == walk.structures_count) return walk.finish(.switched);
    }

    fn toSwitch(walk: *Walk) void {
        assert(walk.read >= 1);
        assert(walk.step == .wanted or walk.step == .names or walk.step == .store_names);
        walk.wanted_count = 0;
        walk.step = .switch_read;
    }

    fn stop(walk: *Walk, failure: store.Failure) void {
        assert(walk.step == .assets or walk.step == .blueprints);
        assert(walk.read >= 1);
        assert(!walk.out);
        walk.expires = @max(walk.expires, walk.reader.expires_latest);
        walk.failure = failure;
        walk.pending = false;
        walk.step = .stop;
    }

    fn finish(walk: *Walk, result: Result) void {
        assert(walk.running());
        assert(!walk.out);
        walk.result = result;
        walk.step = .done;
    }

    /// The answer to the ask `next` gave: its error, or its response, read at `wall`.
    pub fn onAnswer(walk: *Walk, response: queue.AnswerError!*const answer.Response, wall: i64) void {
        assert(walk.out and walk.running());
        walk.out = false;
        if (walk.step == .names) return walk.onNames(response);
        if (walk.step == .structure) return walk.onStructure(response);
        assert(walk.step == .assets or walk.step == .blueprints);
        const got = response catch {
            _ = walk.reader.onError(walk.asked);
            return walk.stop(.failed);
        };
        const verdict = walk.reader.onAnswer(walk.asked, got, wall);
        switch (verdict) {
            .hand_over => |hand| walk.onPage(got, hand.last),
            .stale => {},
            .restart => walk.stop(.changed),
            .failed => |err| switch (err) {
                error.PagesChanged => walk.stop(.changed),
                // A 401 mid-read may be an access token that ran out on a long read: only a
                // 403 marks the read refused until a new grant.
                error.PageFailed => if (got.status == 403) {
                    walk.step = .refused;
                } else walk.stop(.failed),
                // A count past even the routes' bound is still too many pages.
                error.PagesInvalid => walk.stop(if (tooManyPages(got)) .too_many_pages else .failed),
            },
        }
    }

    fn onPage(walk: *Walk, got: *const answer.Response, last: bool) void {
        assert(!walk.pending);
        assert(walk.reader.pages >= 1);
        if (walk.reader.pages > pages_max) return walk.stop(.too_many_pages);
        const parsed = if (walk.step == .assets) blk: {
            walk.data = .{ .items = undefined };
            break :blk inventory.parseAssets(got.body, &walk.data.items);
        } else blk: {
            walk.data = .{ .blueprints = undefined };
            break :blk inventory.parseBlueprints(got.body, &walk.data.blueprints);
        };
        walk.rows = parsed catch return walk.stop(.failed);
        walk.pending = true;
        walk.last = last;
    }

    /// Whether a page's X-Pages is a plain number past `pages_max`.
    fn tooManyPages(got: *const answer.Response) bool {
        const text = got.headers.pages orelse return false;
        const count = std.fmt.parseInt(u32, text, 10) catch return false;
        return count > pages_max;
    }

    fn onNames(walk: *Walk, response: queue.AnswerError!*const answer.Response) void {
        assert(walk.step == .names);
        assert(walk.wanted_count >= 1);
        const got = response catch return walk.afterNames();
        if (got.status != 200) return walk.afterNames();
        walk.data = .{ .names = undefined };
        const kept = inventory.parseNames(got.body, walk.wanted[0..walk.wanted_count], &walk.data.names) catch return walk.afterNames();
        if (kept == 0) return walk.afterNames();
        walk.rows = kept;
        walk.step = .store_names;
    }
};
