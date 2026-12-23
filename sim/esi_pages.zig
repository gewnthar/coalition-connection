//! ESI paged-read workload for the simulation run.
//!
//! A pilot's paged data is read again and again with the real paged read
//! (src/esi/pages.zig), against a scripted ESI whose data changes version at drawn
//! moments, page count and all, even between the pages of one read. Each page asked is
//! answered after a drawn delay, so answers come back in a drawn order; some fail, some
//! lose their Last-Modified, and page 1's X-Pages is now and then missing, 0 or past 512.
//! The caller keeps one stored row per page, as esi_reads does, written as each page is
//! handed over, and sends its stored ETag back: a page that didn't change answers 304.
//! Now and then the process restarts mid-read: every page out and every page handed over
//! is lost, but the stored rows stay, half from one version and half from another.
//!
//! Checked as the run goes:
//!   - no read is ever whole with pages from two versions;
//!   - every page asked is answered exactly once, and no more than `out_max` are out;
//!   - a page is handed over at most once per attempt, and a read restarts at most
//!     `restarts_max` times;
//!   - a read that ends whole has every page its version has.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const esi = cc.esi;
const pages = esi.pages;
const answer = esi.answer;

pub const Error = error{InvariantBroken};

const ticks_total: u32 = 40_000;
const drain_ticks_max: u32 = 1_000;
const delay_ticks_max: u32 = 30;
/// Most pages a version has; one in `huge_per_mille` versions has `pages.pages_max`.
const version_pages_max: u16 = 24;
const huge_per_mille: u32 = 20;
const change_per_mille: u32 = 15;
const restart_per_mille: u32 = 2;
const fail_per_mille: u32 = 10;
const no_last_modified_per_mille: u32 = 10;
const bad_count_per_mille: u32 = 30;
const pending_max: u32 = pages.out_max;
/// Most versions one run makes: well above `ticks_total` times `change_per_mille`.
const versions_max: u32 = 4_096;

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

pub const Counts = struct {
    trace: u64 = fnv_offset,
    asked: u64 = 0,
    answered_200: u64 = 0,
    answered_304: u64 = 0,
    answer_errors: u64 = 0,
    reads_whole: u64 = 0,
    restarts: u64 = 0,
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

/// What the caller stored for a page: the version its data came from, 0 for none.
const Stored = struct { version: u32 = 0 };

const World = struct {
    random: std.Random.DefaultPrng,
    tick: u32 = 0,
    version: u32 = 1,
    version_pages: u16 = 1,
    /// Each version's page count, by version.
    history: [versions_max]u16 = @splat(0),
    stored: [pages.pages_max + 1]Stored = @splat(.{}),
    stored_pages: u16 = 0,
    read: pages.Read = .init(.live, 0),
    reading: bool = false,
    /// The version of each page handed over in the current attempt, 0 for none.
    handed: [pages.pages_max + 1]u32 = @splat(0),
    pending: [pending_max]Pending = undefined,
    pending_len: u32 = 0,
    counts: Counts = .{},

    fn draw(w: *World, bound: u32) u32 {
        assert(bound > 0);
        return w.random.random().uintLessThan(u32, bound);
    }

    fn perMille(w: *World, value: u32) bool {
        return w.draw(1000) < value;
    }

    fn fold(w: *World, value: u64) void {
        w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
    }
};

/// The ETag of a page of a version, and its Last-Modified: one of a few fixed texts.
fn etagOf(version: u32, page: u16) u64 {
    return (@as(u64, version) << 16) | page;
}

const last_modified_texts = [_][]const u8{
    "Wed, 23 Dec 2026 12:00:00 GMT",
    "Wed, 23 Dec 2026 12:00:01 GMT",
    "Wed, 23 Dec 2026 12:00:02 GMT",
    "Wed, 23 Dec 2026 12:00:03 GMT",
    "Wed, 23 Dec 2026 12:00:04 GMT",
    "Wed, 23 Dec 2026 12:00:05 GMT",
    "Wed, 23 Dec 2026 12:00:06 GMT",
};

fn changeVersion(w: *World) void {
    // Consecutive versions never share a Last-Modified, as a real change moves it.
    w.version += 1;
    if (w.perMille(huge_per_mille)) {
        w.version_pages = pages.pages_max;
        w.counts.huge_versions += 1;
    } else w.version_pages = @intCast(1 + w.draw(version_pages_max));
    assert(w.version < versions_max);
    w.history[w.version] = w.version_pages;
    w.counts.version_changes += 1;
    w.fold(0x1000 | w.version);
}

fn startRead(w: *World) void {
    assert(!w.reading);
    assert(w.pending_len == 0);
    w.read = .init(if (w.draw(2) == 0) .live else .background, w.stored_pages);
    w.handed = @splat(0);
    w.reading = true;
}

fn ask(w: *World) Error!void {
    var asks: u32 = 0;
    while (w.read.next()) |next| : (asks += 1) {
        if (asks >= pending_max or w.pending_len >= pending_max) return error.InvariantBroken;
        if (next.page > pages.pages_max) return error.InvariantBroken;
        w.pending[w.pending_len] = .{ .ask = next, .due = w.tick + 1 + w.draw(delay_ticks_max) };
        w.pending_len += 1;
        w.counts.asked += 1;
        w.fold(0x2000 | (@as(u64, next.page) << 8) | next.attempt);
    }
    if (w.read.out != w.pending_len) return error.InvariantBroken;
}

/// ESI's answer to `next` now; X-Pages is written into `x_pages`.
fn respond(w: *World, next: pages.Ask, x_pages: *[8]u8) answer.Response {
    const unchanged = next.use_stored and etagOf(w.stored[next.page].version, next.page) == etagOf(w.version, next.page);
    var headers: answer.Headers = .{};
    if (!w.perMille(no_last_modified_per_mille)) headers.last_modified = last_modified_texts[w.version % last_modified_texts.len];
    if (next.page == 1) headers.pages = pagesText(w, x_pages);
    const status: u16 = if (next.page > w.version_pages) 404 else if (unchanged) 304 else 200;
    return .{ .status = status, .body = "", .headers = headers };
}

fn pagesText(w: *World, x_pages: *[8]u8) ?[]const u8 {
    if (!w.perMille(bad_count_per_mille)) {
        return std.fmt.bufPrint(x_pages, "{d}", .{w.version_pages}) catch unreachable;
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
    const next = w.pending[at].ask;
    w.pending[at] = w.pending[w.pending_len - 1];
    w.pending_len -= 1;
    if (w.perMille(fail_per_mille)) {
        w.counts.answer_errors += 1;
        return judge(w, next, w.read.onError(next), 0);
    }
    var x_pages: [8]u8 = undefined;
    const response = respond(w, next, &x_pages);
    if (response.status == 304) w.counts.answered_304 += 1 else w.counts.answered_200 += 1;
    const version = if (response.status == 304) w.stored[next.page].version else w.version;
    const verdict = w.read.onAnswer(next, &response);
    if (verdict == .hand_over) store(w, next.page, version, response.headers.pages);
    return judge(w, next, verdict, version);
}

/// The caller's write: the page's rows and its esi_reads row in one statement.
fn store(w: *World, page: u16, version: u32, x_pages: ?[]const u8) void {
    assert(page >= 1);
    assert(version != 0);
    w.stored[page] = .{ .version = version };
    if (page == 1) {
        if (x_pages) |text| w.stored_pages = pages.parsePages(text).?;
    }
}

fn judge(w: *World, next: pages.Ask, verdict: pages.Verdict, version: u32) Error!void {
    w.fold(0x3000 | (@as(u64, next.page) << 8) | @backingInt(std.meta.activeTag(verdict)));
    switch (verdict) {
        .hand_over => |hand| {
            if (w.handed[next.page] != 0) return error.InvariantBroken;
            w.handed[next.page] = version;
            if (hand.last) try whole(w);
        },
        .stale => w.counts.stale += 1,
        .restart => {
            if (w.read.restarts() > pages.restarts_max) return error.InvariantBroken;
            w.counts.restarts += 1;
            w.handed = @splat(0);
        },
        .failed => |err| {
            switch (err) {
                error.PagesChanged => w.counts.changed += 1,
                error.PagesInvalid => w.counts.invalid += 1,
                error.PageFailed => w.counts.failed += 1,
            }
            w.handed = @splat(0);
        },
    }
}

/// A whole read: every page of one version, and nothing past them.
fn whole(w: *World) Error!void {
    const count = w.read.pages;
    if (count == 0 or w.read.state != .done) return error.InvariantBroken;
    const version = w.handed[1];
    if (w.history[version] != count) return error.InvariantBroken;
    for (w.handed[1 .. count + 1]) |handed| {
        if (handed != version) return error.InvariantBroken;
    }
    for (w.handed[count + 1 ..]) |handed| {
        if (handed != 0) return error.InvariantBroken;
    }
    w.counts.reads_whole += 1;
    w.fold(0x4000 | (@as(u64, version) << 16) | count);
}

fn step(w: *World) Error!void {
    w.tick += 1;
    if (w.perMille(change_per_mille)) changeVersion(w);
    if (w.perMille(restart_per_mille)) {
        // The process is gone: so are the read, its pages out and what it handed over.
        w.pending_len = 0;
        w.reading = false;
        w.handed = @splat(0);
        w.counts.process_restarts += 1;
        w.fold(0x5000);
    }
    if (w.reading and w.read.idle()) w.reading = false;
    if (!w.reading) startRead(w);
    try ask(w);
    try answerDue(w);
}

fn answerDue(w: *World) Error!void {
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
}

fn drain(w: *World) Error!void {
    var ticks: u32 = 0;
    while (w.pending_len > 0) : (ticks += 1) {
        if (ticks >= drain_ticks_max) return error.InvariantBroken;
        w.tick += 1;
        try answerDue(w);
    }
    if (w.read.out != 0) return error.InvariantBroken;
}

fn runOnce(seed: u64, w: *World) Error!Counts {
    w.* = .{ .random = std.Random.DefaultPrng.init(seed) };
    w.version_pages = @intCast(1 + w.draw(version_pages_max));
    w.history[w.version] = w.version_pages;
    while (w.tick < ticks_total) try step(w);
    try drain(w);
    return w.counts;
}

pub fn run(seed: u64) Error!Counts {
    // The world holds two page tables: keep it off the stack.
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
