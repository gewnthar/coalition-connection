//! The My characters pages (my_characters_page.zig). Their functions take the login
//! (login.zig) as `self`.
//!
//!   `/my-characters` and `/my-characters/<id>` read the session for its user and go home
//!   without one, as the characters page does, then run one Postgres job
//!   (src/users/my_characters.zig) for that user. The person is the session's user and
//!   every statement filters on it: another person's character ID gets the same 404 as one
//!   that doesn't exist, and so does a path whose ID can't be one. Once the rows are read,
//!   the page asks the read jobs (src/esi/character_reads.zig, through `ReadsHook`) for
//!   each character with a part due, and writes what is stored at once. While one of the
//!   person's jobs waits or runs, or a character couldn't be queued yet, the page reloads
//!   itself.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const mine_type = @import("../users/my_characters.zig");
const page = @import("my_characters_page.zig");
const login = @import("login.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const rows_max = mine_type.rows_max;
const list_timeout_ns = constants.postgres_query_timeout_ns;

pub const path = page.path;

/// How the pages reach the read jobs, which live beside the login.
pub const ReadsHook = struct {
    context: *anyopaque,
    /// Asks for a read job for the character of the person; false when the queue is full.
    request: *const fn (context: *anyopaque, character_id: u32, user_id: u64) bool,
    /// Whether a job waits or runs for the character.
    holds: *const fn (context: *anyopaque, character_id: u32) bool,
    /// Whether a job of the person's waits or runs.
    busy: *const fn (context: *anyopaque, user_id: u64) bool,
};

/// One page's job, held from its submission until the driver hands its end back and, for
/// a wait that still waits, until its page is written.
pub const MineHeld = struct {
    tag: ?u64 = null,
    ended: ?pg_driver.JobError!void = null,
    owned: bool = false,
    /// Per row: a read job holds the character, or it couldn't be queued yet.
    held: [rows_max]bool = undefined,
    /// The page reloads itself.
    busy: bool = false,
    /// Unix seconds when the rows were read.
    now: i64 = 0,
    job: mine_type.Job = undefined,

    pub fn free(held: *const MineHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// The character a detail path names: "/my-characters/<digits>", 1 to 2^31 - 1; null for
/// any other.
pub fn characterOf(target: []const u8) ?u32 {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    const prefix = path ++ "/";
    if (!std.mem.startsWith(u8, target[0..end], prefix)) return null;
    const digits = target[prefix.len..end];
    if (digits.len == 0 or digits.len > 10) return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    const id = std.fmt.parseUnsigned(u32, digits, 10) catch return null;
    if (id == 0 or id > mine_type.id_max) return null;
    assert(digits.len <= 10 and target.len > prefix.len);
    return id;
}

/// Whether `target`'s path is one of the pages'.
pub fn matches(target: []const u8) bool {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    return std.mem.eql(u8, target[0..end], path) or std.mem.startsWith(u8, target[0..end], path ++ "/");
}

/// `/my-characters` or `/my-characters/<id>`: the sort is read now; a detail path that
/// names no character is 404 at once; then the session's lookup, for its user.
pub fn startMine(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .my_characters and wait.step == .free);
    assert(request.method == .get or request.method == .head);
    const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
    const query = if (end < request.target.len) request.target[end + 1 ..] else "";
    wait.mine_sort, wait.mine_descending = page.parseQuery(query);
    if (!std.mem.eql(u8, request.target[0..end], path)) {
        wait.mine_character = characterOf(request.target) orelse return self.settle(wait, .missing);
    }
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// Submits the page's read for the session's user.
pub fn startMining(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.user != 0 and wait.route == .my_characters);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.mines, 0..) |*held, at| {
        if (held.free()) break at;
    } else return self.finish(index, .unavailable);
    const held = &self.mines[slot];
    // The person is the session's user, never a field of the request.
    held.job.init(wait.user, wait.mine_character);
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, list_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeMine(self, slot);
            return self.finish(index, .unavailable);
        },
    };
    held.tag = tag;
    wait.step = .mining;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Hands the job in `slot` to its wait, if it still waits: the page, a 404 for a character
/// that isn't the person's, or a retry.
pub fn onMined(self: anytype, slot: usize, now: u64) void {
    const held = &self.mines[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    const ended_well = if (result) |_| held.job.done and held.job.failure == null else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeMine(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .mining and wait.route == .my_characters);
    wait.tag = 0;
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) {
        freeMine(self, slot);
        return self.finish(index, .unavailable);
    }
    if (wait.mine_character != 0 and held.job.count == 0) {
        freeMine(self, slot);
        return self.finish(index, .missing);
    }
    held.now = self.unixNow(now);
    askReads(self, held, wait.user);
    held.owned = true;
    wait.mine = @intCast(slot);
    self.finish(index, .mine_page);
}

/// Asks for a read job for each character with a part due, and notes which a job holds.
fn askReads(self: anytype, held: *MineHeld, user: u64) void {
    assert(held.job.done and held.job.count <= rows_max);
    assert(user != 0);
    @memset(held.held[0..held.job.count], false);
    held.busy = false;
    const hook = self.reads orelse return;
    var full = false;
    for (held.job.rows[0..held.job.count], held.held[0..held.job.count]) |*mine, *holds| {
        if (page.anyDue(mine, held.job.ticked, held.now)) {
            const queued = hook.request(hook.context, mine.id, user);
            full = full or !queued;
            // One that couldn't be queued is read on a later reload.
            holds.* = true;
        } else holds.* = hook.holds(hook.context, mine.id);
    }
    // A full queue is not one of the person's jobs: the page reloads only while one waits
    // or runs, and a character not queued is asked for again the next time it opens.
    held.busy = hook.busy(hook.context, user);
    assert(!full or held.job.count > 0);
}

/// Frees the job in `slot`, leaving none of its rows behind.
pub fn freeMine(self: anytype, slot: usize) void {
    const held = &self.mines[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.* = .{};
    assert(held.free());
}

/// Renders the wait's page from the job it holds, with its headers, into the characters
/// page's buffer.
pub fn minePage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .my_characters and count.* == 1);
    const held = &self.mines[wait.mine.?];
    assert(held.owned and held.tag == null);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    if (wait.mine_character != 0) {
        return page.renderDetail(self.characters_buffer, &held.job, held.now, held.busy, held.held[0]);
    }
    const view: page.View = .{ .sort = wait.mine_sort, .descending = wait.mine_descending, .now = held.now, .busy = held.busy, .held = &held.held };
    return page.renderList(self.characters_buffer, &held.job, &view);
}

comptime {
    assert(@sizeOf(MineHeld) <= constants.login_mine_size_max);
    assert(constants.login_mines_max > 0 and constants.login_mines_max <= std.math.maxInt(u8));
}

const testing = std.testing;

test "my characters: a detail path names one ID, and nothing else is one" {
    try testing.expectEqual(@as(?u32, 90000001), characterOf("/my-characters/90000001"));
    try testing.expectEqual(@as(?u32, 5), characterOf("/my-characters/5?sort=sp"));
    try testing.expectEqual(@as(?u32, null), characterOf("/my-characters/"));
    try testing.expectEqual(@as(?u32, null), characterOf("/my-characters/0"));
    try testing.expectEqual(@as(?u32, null), characterOf("/my-characters/2147483648"));
    try testing.expectEqual(@as(?u32, null), characterOf("/my-characters/12a"));
    try testing.expectEqual(@as(?u32, null), characterOf("/my-characters/1/2"));
    try testing.expect(matches("/my-characters"));
    try testing.expect(matches("/my-characters?sort=wallet"));
    try testing.expect(matches("/my-characters/x"));
    try testing.expect(!matches("/my-charactersx"));
}
