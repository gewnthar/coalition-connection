//! ESI paged-read workload for the simulation run.
//!
//! A pilot's paged data is read again and again with the real paged read
//! (src/esi/pages.zig), against a scripted ESI whose data changes version at drawn
//! moments, page count and all, even between the pages of one read. Each page asked is
//! answered after a drawn delay, so answers come back in a drawn order; some fail, some
//! lose their Last-Modified, and page 1's X-Pages is now and then missing, 0 or past 512.
//! A change touches page 1 only now and then, so its ETag often outlives a change that
//! adds or rewrites later pages. The caller keeps one stored row per page, as esi_reads
//! does, written as each page is handed over, and sends its stored ETag back: a page that
//! didn't change answers 304. One tick is one second of the wall clock; every answer
//! comes without Expires, so a restart waits out the minute it counts as.
//! Now and then the process restarts mid-read: every page out and every page handed over
//! is lost, but the stored rows stay, half from one version and half from another.
//!
//! Checked as the run goes:
//!   - no read is ever whole with pages from two versions;
//!   - every page asked is answered exactly once, and no more than `out_max` are out;
//!   - a page is handed over at most once per attempt, and a read restarts at most
//!     `restarts_max` times;
//!   - a read that ends whole has every page its version has;
//!   - a restart asks nothing before the Expires its pages were answered with.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const esi = cc.esi;
const pages = esi.pages;
const answer = esi.answer;
const cache = esi.cache;

pub const Error = error{InvariantBroken};

const ticks_total: u32 = 40_000;
const drain_ticks_max: u32 = 1_000;
const delay_ticks_max: u32 = 8;
/// Most pages a version has; one in `huge_per_mille` versions has `pages.pages_max`.
const version_pages_max: u16 = 24;
const huge_per_mille: u32 = 20;
/// A version of `pages.pages_max` pages stays this long, with no failed page or missing
/// header, so a read of it can end whole.
const huge_calm_ticks: u32 = 2_000;
const change_per_mille: u32 = 15;
const restart_per_mille: u32 = 2;
const fail_per_mille: u32 = 10;
const no_last_modified_per_mille: u32 = 10;
const bad_count_per_mille: u32 = 30;
const pending_max: u32 = pages.out_max;
/// Most versions one run makes: well above `ticks_total` times `change_per_mille`.
const versions_max: u32 = 4_096;

/// Each page changes in one of this many changes; page 1 in one of `first_change_odds`.
const page_change_odds: u32 = 2;
const first_change_odds: u32 = 4;

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

pub const Counts = struct {
    trace: u64 = fnv_offset,
    asked: u64 = 0,
    answered_200: u64 = 0,
    answered_304: u64 = 0,
    answer_errors: u64 = 0,
    reads_whole: u64 = 0,
    /// Whole reads of `pages.pages_max` pages.
    reads_whole_huge: u64 = 0,
    restarts: u64 = 0,
    /// Restarts on a 304 for page 1 whose stored count was for another version.
    restarts_first: u64 = 0,
    changed: u64 = 0,
    invalid: u64 = 0,
    failed: u64 = 0,
    stale: u64 = 0,
    version_changes: u64 = 0,
    process_restarts: u64 = 0,
    bad_counts: u64 = 0,
    huge_versions: u64 = 0,
};

const Pending = struct { ask: pages.Ask, due: u32 };

/// What the caller stored for a page: the ETag it was answered with, 0 for none.
const Stored = struct { etag: u64 = 0 };

const World = struct {
    random: std.Random.DefaultPrng,
    tick: u32,
    version: u32,
    version_pages: u16,
    /// Each version's page count, by version.
    history: [versions_max]u16,
    /// The version in which each page last changed: its ETag.
    page_changed: [pages.pages_max + 1]u32,
    stored: [pages.pages_max + 1]Stored,
    stored_first: pages.Stored,
    read: pages.Read,
    reading: bool,
    /// The server's version when each page handed over in this attempt was answered.
    handed: [pages.pages_max + 1]u32,
    /// When the read last restarted, and the latest Expires it was answered with.
    restarted_at: u32,
    /// No change comes before this tick.
    calm_until: u32,
    pending: [pending_max]Pending,
    pending_len: u32,
    counts: Counts,

    /// Resets the world in place: it is too large to build and copy.
    fn reset(w: *World, seed: u64) void {
        w.random = std.Random.DefaultPrng.init(seed);
        w.tick = 0;
        w.version = 1;
        w.version_pages = 1;
        @memset(&w.history, 0);
        @memset(&w.page_changed, 1);
        @memset(&w.stored, .{});
        w.stored_first = .{};
        w.read = .init(.live, .{});
        w.reading = false;
        @memset(&w.handed, 0);
        w.restarted_at = 0;
        w.calm_until = 0;
        w.pending_len = 0;
        w.counts = .{};
        assert(w.counts.trace == fnv_offset);
        assert(w.history[1] == 0);
    }

    fn draw(w: *World, bound: u32) u32 {
        assert(bound > 0);
        const value = w.random.random().uintLessThan(u32, bound);
        assert(value < bound);
        return value;
    }

    fn perMille(w: *World, value: u32) bool {
        assert(value <= 1000);
        return w.draw(1000) < value;
    }

    fn fold(w: *World, value: u64) void {
        const before = w.counts.trace;
        w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
        assert(w.counts.trace != before or value == 0);
    }

    fn wall(w: *const World) i64 {
        return w.tick;
    }
};

/// One Last-Modified per version, a second apart from noon on.
fn lastModifiedText(version: u32, buffer: *[29]u8) []const u8 {
    assert(version < versions_max);
    const seconds = 12 * 3600 + version;
    const text = std.fmt.bufPrint(buffer, "Wed, 23 Dec 2026 {d:0>2}:{d:0>2}:{d:0>2} GMT", .{ seconds / 3600, (seconds / 60) % 60, seconds % 60 }) catch unreachable;
    assert(text.len == buffer.len);
    return text;
}

fn changeVersion(w: *World) void {
    assert(w.version + 1 < versions_max);
    w.version += 1;
    if (w.perMille(huge_per_mille)) {
        w.version_pages = pages.pages_max;
        w.calm_until = w.tick + huge_calm_ticks;
        w.counts.huge_versions += 1;
    } else w.version_pages = @intCast(1 + w.draw(version_pages_max));
    w.history[w.version] = w.version_pages;
    if (w.draw(first_change_odds) == 0) w.page_changed[1] = w.version;
    for (w.page_changed[2..]) |*changed| {
        if (w.draw(page_change_odds) == 0) changed.* = w.version;
    }
    assert(w.history[w.version] >= 1);
    w.counts.version_changes += 1;
    w.fold(0x1000 | w.version);
}

fn startRead(w: *World) void {
    assert(!w.reading);
    assert(w.pending_len == 0);
    w.read = .init(if (w.draw(2) == 0) .live else .background, w.stored_first);
    @memset(&w.handed, 0);
    w.reading = true;
}

fn ask(w: *World) Error!void {
    var asks: u32 = 0;
    while (w.read.next(w.wall())) |next| : (asks += 1) {
        if (asks >= pending_max or w.pending_len >= pending_max) return error.InvariantBroken;
        if (next.page > pages.pages_max) return error.InvariantBroken;
        // Every answer comes without Expires: a restart waits out the minute.
        if (next.attempt > 0 and w.tick < w.restarted_at + 60) return error.InvariantBroken;
        w.pending[w.pending_len] = .{ .ask = next, .due = w.tick + 1 + w.draw(delay_ticks_max) };
        w.pending_len += 1;
        w.counts.asked += 1;
        w.fold(0x2000 | (@as(u64, next.page) << 8) | next.attempt);
    }
    if (w.read.out != w.pending_len) return error.InvariantBroken;
}

/// ESI's answer to `next` now; its texts are written into `texts`.
fn respond(w: *World, next: pages.Ask, texts: *Texts) answer.Response {
    assert(next.page >= 1);
    assert(w.version_pages >= 1);
    const unchanged = next.use_stored and w.stored[next.page].etag == w.page_changed[next.page];
    var headers: answer.Headers = .{};
    if (w.tick < w.calm_until or !w.perMille(no_last_modified_per_mille)) headers.last_modified = lastModifiedText(w.version, &texts.last_modified);
    // A 304 for page 1 leaves X-Pages out now and then, as nothing says it must repeat it.
    if (next.page == 1 and !(unchanged and w.draw(2) == 0)) headers.pages = pagesText(w, &texts.pages);
    const status: u16 = if (next.page > w.version_pages) 404 else if (unchanged) 304 else 200;
    return .{ .status = status, .body = "", .headers = headers };
}

const Texts = struct { pages: [8]u8, last_modified: [29]u8 };

fn pagesText(w: *World, buffer: *[8]u8) ?[]const u8 {
    assert(w.version_pages >= 1);
    assert(w.version_pages <= pages.pages_max);
    if (w.tick < w.calm_until or !w.perMille(bad_count_per_mille)) {
        return std.fmt.bufPrint(buffer, "{d}", .{w.version_pages}) catch unreachable;
    }
    w.counts.bad_counts += 1;
    return switch (w.draw(3)) {
        0 => null,
        1 => "0",
        else => "513",
    };
}

fn answerOne(w: *World, at: u32) Error!void {
    assert(at < w.pending_len);
    assert(w.reading);
    const next = w.pending[at].ask;
    w.pending[at] = w.pending[w.pending_len - 1];
    w.pending_len -= 1;
    if (w.tick >= w.calm_until and w.perMille(fail_per_mille)) {
        w.counts.answer_errors += 1;
        return judge(w, next, w.read.onError(next));
    }
    var texts: Texts = undefined;
    const response = respond(w, next, &texts);
    if (response.status == 304) w.counts.answered_304 += 1 else w.counts.answered_200 += 1;
    const restarts_before = w.read.restarts();
    const verdict = w.read.onAnswer(next, &response, w.wall());
    if (verdict == .hand_over) {
        // A page is handed over at most once an attempt.
        if (w.handed[next.page] != 0) return error.InvariantBroken;
        store(w, next.page, &response);
    }
    if (verdict == .restart and next.page == 1) w.counts.restarts_first += 1;
    if (verdict == .restart and w.read.restarts() != restarts_before + 1) return error.InvariantBroken;
    return judge(w, next, verdict);
}

/// The caller's write: the page's rows and its esi_reads row in one statement. Page 1's
/// row keeps the count and the Last-Modified it came with.
fn store(w: *World, page: u16, response: *const answer.Response) void {
    assert(page >= 1);
    assert(response.status == 200 or response.status == 304);
    w.stored[page] = .{ .etag = w.page_changed[page] };
    w.handed[page] = w.version;
    if (page != 1) return;
    const count = if (response.headers.pages) |text| pages.parsePages(text).? else w.stored_first.pages;
    const last_modified = if (response.headers.last_modified) |text| cache.httpDate(text) catch null else null;
    if (response.headers.pages != null or response.status == 200) {
        w.stored_first = .{ .pages = count, .last_modified = last_modified };
    }
}

fn judge(w: *World, next: pages.Ask, verdict: pages.Verdict) Error!void {
    assert(next.page >= 1);
    assert(w.read.out == w.pending_len);
    w.fold(0x3000 | (@as(u64, next.page) << 8) | @backingInt(std.meta.activeTag(verdict)));
    switch (verdict) {
        .hand_over => |hand| {
            if (w.handed[next.page] == 0) return error.InvariantBroken;
            if (hand.last) try whole(w);
        },
        .stale => w.counts.stale += 1,
        .restart => {
            if (w.read.restarts() > pages.restarts_max) return error.InvariantBroken;
            w.counts.restarts += 1;
            w.restarted_at = w.tick;
            @memset(&w.handed, 0);
        },
        .failed => |err| {
            switch (err) {
                error.PagesChanged => w.counts.changed += 1,
                error.PagesInvalid => w.counts.invalid += 1,
                error.PageFailed => w.counts.failed += 1,
            }
            @memset(&w.handed, 0);
        },
    }
}

/// A whole read: every page of one version, and nothing past them.
fn whole(w: *World) Error!void {
    const count = w.read.pages;
    if (count == 0 or w.read.state != .done) return error.InvariantBroken;
    const version = w.handed[1];
    if (version == 0 or w.history[version] != count) return error.InvariantBroken;
    for (w.handed[1 .. count + 1]) |handed| {
        if (handed != version) return error.InvariantBroken;
    }
    for (w.handed[count + 1 ..]) |handed| {
        if (handed != 0) return error.InvariantBroken;
    }
    w.counts.reads_whole += 1;
    if (count == pages.pages_max) w.counts.reads_whole_huge += 1;
    w.fold(0x4000 | (@as(u64, version) << 16) | count);
}

fn step(w: *World) Error!void {
    assert(w.pending_len <= pending_max);
    w.tick += 1;
    if (w.perMille(change_per_mille) and w.tick >= w.calm_until) changeVersion(w);
    if (w.perMille(restart_per_mille)) {
        // The process is gone: so are the read, its pages out and what it handed over.
        w.pending_len = 0;
        w.reading = false;
        @memset(&w.handed, 0);
        w.counts.process_restarts += 1;
        w.fold(0x5000);
    }
    if (w.reading and w.read.idle()) w.reading = false;
    if (!w.reading) startRead(w);
    try ask(w);
    try answerDue(w);
    assert(w.pending_len <= pending_max);
}

fn answerDue(w: *World) Error!void {
    assert(w.pending_len <= pending_max);
    var rounds: u32 = 0;
    while (rounds < pending_max) : (rounds += 1) {
        var due: [pending_max]u32 = undefined;
        var due_len: u32 = 0;
        for (w.pending[0..w.pending_len], 0..) |pending, index| {
            if (pending.due <= w.tick) {
                due[due_len] = @intCast(index);
                due_len += 1;
            }
        }
        if (due_len == 0) return;
        try answerOne(w, due[w.draw(due_len)]);
    }
    assert(rounds == pending_max);
}

fn drain(w: *World) Error!void {
    assert(w.pending_len <= pending_max);
    var ticks: u32 = 0;
    while (w.pending_len > 0) : (ticks += 1) {
        if (ticks >= drain_ticks_max) return error.InvariantBroken;
        w.tick += 1;
        try answerDue(w);
    }
    if (w.read.out != 0) return error.InvariantBroken;
}

fn runOnce(seed: u64, w: *World) Error!Counts {
    w.reset(seed);
    w.version_pages = @intCast(1 + w.draw(version_pages_max));
    w.history[w.version] = w.version_pages;
    while (w.tick < ticks_total) try step(w);
    try drain(w);
    assert(w.pending_len == 0);
    assert(w.tick >= ticks_total);
    return w.counts;
}

pub fn run(seed: u64) Error!Counts {
    // The world holds several page tables: keep it off the stack.
    const static = struct {
        var world: World = undefined;
    };
    const counts = try runOnce(seed, &static.world);
    const again = try runOnce(seed, &static.world);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    assert(counts.asked > 0);
    return counts;
}
