//! The Build page (build_page.zig). Its functions take the login (login.zig) as `self`.
//!
//!   `/build` and `/build/<type>` parse their address at once, read the session for its
//!   user and go home without one, as Inventory does. On the search page, or for a thing
//!   the book has no recipe for, the page is written from the book alone. Otherwise the
//!   recipe is copied out of the current book and one Postgres job
//!   (src/industry/mine.zig) reads what the session's user has, in slots of its own;
//!   every statement filters on that user. Before the job, every item and blueprint the
//!   whole chain may name is listed from the book (src/industry/planner.zig), so the job
//!   reads what the person holds and owns of each. The book comes through `BookHook`, from
//!   the two copies beside the login (src/industry/shelf.zig), with the planner.
//!
//!   Who can do it (roadmap core 87): the job also reads the blueprint's other activities,
//!   the skills' names and each character's jobs holding a slot, and its skills are those of
//!   the recipe, the slot skills and every recipe the chain may use, as many as fit beside
//!   room kept for the other activities' skills. A search that finds things runs a job too,
//!   for the person's characters and the skills of what was found, so each result says how
//!   many can make it.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const book_type = @import("../industry/book.zig");
const planner_type = @import("../industry/planner.zig");
const mine = @import("../industry/mine.zig");
const address = @import("build_address.zig");
const plan = @import("build_plan.zig");
const page = @import("build_page.zig");
const by_hand = @import("../industry/by_hand.zig");
const login = @import("login.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const list_timeout_ns = constants.postgres_query_timeout_ns;

/// Hands the login the book pages read, or null before the first fill.
pub const BookHook = struct {
    context: *anyopaque,
    book: *const fn (context: *anyopaque) ?*const book_type.Book,
    /// Works out the whole chain; shared with the book's fill, used only within one call.
    planner: *planner_type.Planner,
};

/// One page's job, held from its submission until the driver hands its end back and, for
/// a wait that still waits, until its page is written.
pub const BuildHeld = struct {
    tag: ?u64 = null,
    ended: ?pg_driver.JobError!void = null,
    owned: bool = false,
    ask: address.Ask = .{},
    /// The recipe was copied and the job submitted.
    ran: bool = false,
    snapshot: plan.Snapshot = undefined,
    mine_ask: mine.Ask = .{},
    job: mine.Job = undefined,
    /// The chain may name more items than were listed for the job.
    chain_cut: bool = false,
    /// The book's stamp when the chain was listed: a fill since may name other items.
    book_stamp: u64 = 0,
    /// The job is a search's: no recipe was copied.
    search: bool = false,

    pub fn free(held: *const BuildHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// Whether `target` is the page's.
pub fn matches(target: []const u8) bool {
    assert(target.len <= constants.http_request_size_max);
    return address.productOf(target) != null;
}

/// `/build`: the address is parsed now into the wait; then the session's lookup.
pub fn startBuild(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .build and wait.step == .free);
    assert(request.method == .get or request.method == .head);
    address.parse(request.target, &wait.build_ask);
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// Writes the page from the book alone, or submits the person's job for the recipe.
pub fn startReading(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.user != 0 and wait.route == .build);
    const book = bookOf(self);
    const recipe = if (book != null and wait.build_ask.product != 0) book.?.recipeOf(wait.build_ask.product) else null;
    var found: [book_type.found_max]u32 = undefined;
    const found_count = if (book != null and recipe == null) searchOf(book.?, &wait.build_ask, &found) else 0;
    // An empty search, or a thing nothing makes: written from the book and the address
    // alone, with no slot and no Postgres.
    if (recipe == null and found_count == 0) return self.finish(index, .build_page);
    const searching = recipe == null;
    const storage = self.storage orelse return unread(self, index, searching);
    if (storage.stopping) return unread(self, index, searching);
    const slot = for (self.builds, 0..) |*held, at| {
        if (held.free()) break at;
    } else return unread(self, index, searching);
    const held = &self.builds[slot];
    held.ask = wait.build_ask;
    if (recipe) |known| {
        askThing(self, held, book.?, known);
    } else askFound(held, book.?, found[0..found_count]);
    // The person is the session's user, never a field of the request.
    held.job.init(wait.user, &held.mine_ask);
    held.ran = true;
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, list_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeBuild(self, slot);
            return unread(self, index, searching);
        },
    };
    held.tag = tag;
    wait.step = .reading_build;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Without the person's job: a search is written from the book alone, without its counts;
/// a thing's page is answered 503, since a retry may work.
fn unread(self: anytype, index: u32, searching: bool) void {
    assert(self.waits[index].route == .build);
    assert(self.waits[index].build == null);
    if (searching) return self.finish(index, .build_page);
    self.finish(index, .unavailable);
}

/// What a search finds, when it is one the page runs: nothing for no search.
fn searchOf(book: *const book_type.Book, ask: *const address.Ask, out: *[book_type.found_max]u32) u8 {
    assert(ask.product == 0 or book.recipeOf(ask.product) == null);
    assert(ask.search_len <= book_type.search_size_max);
    if (ask.product != 0 or ask.search_refused or ask.search_len < book_type.search_size_min) return 0;
    const result = book.search(ask.searchSlice(), out);
    assert(result.count <= book_type.found_max);
    return result.count;
}

/// The job for a thing's page: its recipe, its chain and who can do each.
fn askThing(self: anytype, held: *BuildHeld, book: *const book_type.Book, recipe: *const book_type.Recipe) void {
    assert(recipe.product == held.ask.product);
    assert(held.tag == null and !held.ran);
    held.search = false;
    held.snapshot.take(book, recipe);
    held.snapshot.askOf(&held.ask, &held.mine_ask);
    const ask = &held.mine_ask;
    for (by_hand.slot_skills) |skill| ask.addSkill(skill.id);
    ask.activities = true;
    ask.names = true;
    ask.slots = true;
    const reached = planner_type.reach(self.books.?.planner, book, recipe.product, &ask.chain_types, &ask.chain_sources);
    ask.chain_type_count = reached.types;
    ask.chain_source_count = reached.sources;
    held.chain_cut = reached.cut;
    held.book_stamp = book.stamp;
    for (ask.chainTypes()) |type_id| {
        const part = book.recipeOf(type_id) orelse continue;
        for (book.skillsOf(part)) |skill| ask.addChainSkill(skill.type_id);
    }
    assert(ask.skill_count <= mine.skill_union_max);
}

/// The job for a search: the person's characters and the skills of what was found.
fn askFound(held: *BuildHeld, book: *const book_type.Book, found: []const u32) void {
    assert(found.len > 0 and found.len <= book_type.found_max);
    assert(held.tag == null and !held.ran);
    held.search = true;
    held.chain_cut = false;
    held.book_stamp = book.stamp;
    held.mine_ask = .{};
    for (found) |product| {
        const recipe = book.recipeOf(product).?;
        for (book.skillsOf(recipe)) |skill| held.mine_ask.addSkill(skill.type_id);
    }
    assert(held.mine_ask.material_count == 0 and held.mine_ask.blueprint == 0);
}

pub fn bookOf(self: anytype) ?*const book_type.Book {
    const hook = self.books orelse return null;
    assert(@intFromPtr(hook.book) != 0);
    return hook.book(hook.context);
}

/// Hands the job in `slot` to its wait, if it still waits: the page, or a retry.
pub fn onRead(self: anytype, slot: usize, now: u64) void {
    const held = &self.builds[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned and held.ran);
    const ended_well = if (result) |_| held.job.done and held.job.failure == null else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeBuild(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .reading_build and wait.route == .build);
    wait.tag = 0;
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) {
        const searching = held.search;
        freeBuild(self, slot);
        return unread(self, index, searching);
    }
    held.owned = true;
    wait.build = @intCast(slot);
    self.finish(index, .build_page);
    _ = now;
}

/// Takes the end of a job one of the page's slots holds, if one does.
pub fn takeEnd(self: anytype, done: pg_driver.Done) bool {
    assert(done.tag != 0);
    assert(self.builds.len == constants.login_builds_max);
    for (self.builds) |*held| {
        if (held.tag != done.tag) continue;
        assert(held.ended == null);
        held.ended = done.result;
        return true;
    }
    return false;
}

/// Frees the job in `slot`, leaving none of its rows behind.
pub fn freeBuild(self: anytype, slot: usize) void {
    const held = &self.builds[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    std.crypto.secureZero(u8, std.mem.asBytes(&held.ask));
    std.crypto.secureZero(u8, std.mem.asBytes(&held.mine_ask));
    std.crypto.secureZero(u8, std.mem.asBytes(&held.snapshot));
    held.* = .{};
    assert(held.free());
}

/// Renders the wait's page, with its headers, into the characters page's buffer.
pub fn buildPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .build and count.* == 1);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    const slot = wait.build orelse {
        const alone: page.View = .{ .book = bookOf(self), .snapshot = null, .job = null };
        return page.render(self.characters_buffer, &wait.build_ask, &alone);
    };
    const held = &self.builds[slot];
    assert(held.owned and held.tag == null and held.ran);
    if (held.search) {
        // A fill since the job may find things whose skills it didn't read.
        const found: page.View = .{ .book = bookOf(self), .snapshot = null, .job = &held.job, .chain_cut = bookOf(self).?.stamp != held.book_stamp };
        return page.render(self.characters_buffer, &held.ask, &found);
    }
    const view: page.View = .{
        .book = bookOf(self),
        .snapshot = &held.snapshot,
        .job = &held.job,
        .planner = self.books.?.planner,
        .chain_cut = held.chain_cut or bookOf(self).?.stamp != held.book_stamp,
    };
    // A recipe was copied from a book, and a book once filled is never taken away.
    assert(view.book != null);
    return page.render(self.characters_buffer, &held.ask, &view);
}

comptime {
    assert(@sizeOf(BuildHeld) <= constants.login_build_size_max);
    assert(constants.login_builds_max > 0 and constants.login_builds_max <= std.math.maxInt(u8));
}

const testing = std.testing;

test "build: only the page's own paths are the page's" {
    try testing.expect(matches("/build"));
    try testing.expect(matches("/build?q=rif"));
    try testing.expect(matches("/build/587?n=2"));
    try testing.expect(!matches("/build/"));
    try testing.expect(!matches("/buildx"));
    try testing.expect(!matches("/inventory"));
}
