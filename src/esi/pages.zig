//! Paged reads (roadmap core 25): one read of a paged route, page by page, never handing
//! a caller a mix of two versions as one read.
//!
//! Page 1 goes first, in the caller's lane; its X-Pages says how many pages there are
//! (at most `esi_pages_max`). The others go as background requests, at most
//! `esi_page_reads_out_max` out at once for one read, and each page is handed over as it
//! arrives. Every page's Last-Modified must equal page 1's, compared as times: if one
//! differs, is missing or can't be read, the read starts over with no stored ETags, at
//! most `esi_page_restarts_max` times, then ends with `error.PagesChanged`. A restart asks
//! nothing before the latest Expires any page of the read was answered with, as ESI bans
//! asking again before it. A caller treats what it was handed as one read only once
//! `last` says the read is whole, and then drops any rows it stored past `pages`; a
//! restart tells it to drop what it was handed.
//!
//! X-Pages: missing, 0, unreadable or past `esi_pages_max` ends the read with
//! `error.PagesInvalid` rather than guess a count and hand over part of a read as whole.
//! A 304 for page 1 without X-Pages counts the pages the caller stored with page 1's row,
//! but only when its Last-Modified is the one stored with them; otherwise pages may have
//! been added past an unchanged page 1, and the read starts over.
//!
//! The read never calls the queue: it says which page to ask for next, and the caller
//! queues it and brings back every answer it gets, error or not, exactly once, even after
//! the read has ended. Each page asked carries the attempt it belongs to, so an answer
//! from before a restart is told apart and dropped. Routes paged by a cursor are not
//! read here.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const answer = @import("answer.zig");
const route = @import("route.zig");
const rate = @import("limits.zig");
const cache = @import("cache.zig");

pub const pages_max = route.pages_max;
pub const out_max = constants.esi_page_reads_out_max;
pub const restarts_max = constants.esi_page_restarts_max;

pub const Error = error{
    /// Page 1's X-Pages was missing, 0, unreadable or past `pages_max`, or a 304 had none
    /// and the caller stored no count.
    PagesInvalid,
    /// The pages' Last-Modified still differed after `restarts_max` restarts.
    PagesChanged,
    /// A page's answer was an error, or a status other than 200 (or 304 when its stored
    /// ETag was sent). The caller has that answer in hand.
    PageFailed,
};

/// A page to queue now.
pub const Ask = struct {
    page: u16,
    lane: rate.Lane,
    attempt: u8,
    /// Send the ETag the caller stored for this page; false after a restart.
    use_stored: bool,
};

/// What to do with an answer.
pub const Verdict = union(enum) {
    /// Hand the page over as part of the current attempt; `last` when the read is whole.
    hand_over: struct { last: bool },
    /// An answer for an earlier attempt, or after the read ended: drop it.
    stale,
    /// Drop every page handed over for this read: it starts over.
    restart,
    /// The read is over with this error; drop every page handed over for it.
    failed: Error,
};

pub const State = enum(u8) { running, done, failed };

const Pages = std.StaticBitSet(pages_max + 1);

/// What the caller stored with page 1's row from its last whole read.
pub const Stored = struct {
    /// Page 1's X-Pages; 0 for none.
    pages: u16 = 0,
    /// Page 1's Last-Modified, in Unix seconds.
    last_modified: ?i64 = null,
};

pub const Read = struct {
    lane: rate.Lane,
    /// From the caller's stored row, for a 304 for page 1 without X-Pages.
    stored: Stored,
    state: State = .running,
    attempt: u8 = 0,
    /// Pages in the current attempt, 0 until page 1 answers.
    pages: u16 = 0,
    next_page: u16 = 1,
    /// Pages asked for and not yet answered, of every attempt.
    out: u16 = 0,
    asked: Pages = .empty,
    arrived: Pages = .empty,
    arrived_count: u16 = 0,
    /// Page 1's Last-Modified in Unix seconds, null when missing or unreadable.
    last_modified: ?i64 = null,
    /// The latest Expires of any page answered, as `cache.expiresAt` reads it.
    expires_latest: i64 = 0,
    /// A restart asks nothing before this time (Unix seconds): the pages it asks for again
    /// were answered with an Expires, and ESI bans asking again before it.
    not_before: i64 = 0,

    /// A stored count past `pages_max` came from storage that can't be trusted: it counts
    /// as none.
    pub fn init(lane: rate.Lane, stored: Stored) Read {
        const pages_stored: u16 = if (stored.pages <= pages_max) stored.pages else 0;
        const read: Read = .{ .lane = lane, .stored = .{ .pages = pages_stored, .last_modified = stored.last_modified } };
        assert(read.stored.pages == stored.pages or read.stored.pages == 0);
        assert(read.stored.pages <= pages_max);
        return read;
    }

    /// The next page to queue at `wall` (Unix seconds), or null when none may go now.
    pub fn next(read: *Read, wall: i64) ?Ask {
        assert(read.out <= out_max);
        assert(read.next_page >= 1);
        if (read.state != .running or read.out == out_max or wall < read.not_before) return null;
        const is_first = read.next_page == 1;
        // Until page 1 answers, the count is unknown and nothing else goes.
        if (!is_first and read.next_page > read.pages) return null;
        if (is_first and read.asked.isSet(1)) return null;
        const page = read.next_page;
        read.asked.set(page);
        read.out += 1;
        if (!is_first) read.next_page += 1;
        return .{
            .page = page,
            .lane = if (is_first) read.lane else .background,
            .attempt = read.attempt,
            .use_stored = read.attempt == 0,
        };
    }

    /// The answer to `ask` failed (deadline, pool, a reply that couldn't be read).
    pub fn onError(read: *Read, ask: Ask) Verdict {
        assert(read.out > 0);
        assert(ask.page >= 1 and ask.page <= pages_max);
        read.out -= 1;
        if (read.state != .running or ask.attempt != read.attempt) return .stale;
        assert(read.asked.isSet(ask.page) and !read.arrived.isSet(ask.page));
        return read.fail(error.PageFailed);
    }

    /// The answer to `ask`, read at `wall` (Unix seconds).
    pub fn onAnswer(read: *Read, ask: Ask, response: *const answer.Response, wall: i64) Verdict {
        assert(read.out > 0);
        assert(ask.page >= 1 and ask.page <= pages_max);
        read.out -= 1;
        if (read.state != .running or ask.attempt != read.attempt) return .stale;
        assert(read.asked.isSet(ask.page) and !read.arrived.isSet(ask.page));
        read.expires_latest = @max(read.expires_latest, cache.expiresAt(response.headers.expires, wall));
        const unchanged_ok = ask.use_stored and response.status == 304;
        if (response.status != 200 and !unchanged_ok) return read.fail(error.PageFailed);
        const last_modified = lastModifiedOf(&response.headers);
        if (ask.page == 1) {
            if (read.first(response, last_modified)) |verdict| return verdict;
        } else if (read.last_modified == null or last_modified != read.last_modified) {
            return read.restart();
        }
        read.arrived.set(ask.page);
        read.arrived_count += 1;
        assert(read.arrived_count <= read.pages);
        const last = read.arrived_count == read.pages;
        if (last) read.state = .done;
        return .{ .hand_over = .{ .last = last } };
    }

    /// Takes page 1's count and Last-Modified; returns the verdict when the read can't go
    /// on as it is.
    fn first(read: *Read, response: *const answer.Response, last_modified: ?i64) ?Verdict {
        assert(read.pages == 0);
        assert(read.next_page == 1);
        var pages: u16 = 0;
        if (response.headers.pages) |text| {
            pages = parsePages(text) orelse return read.fail(error.PagesInvalid);
        } else if (response.status == 304) {
            if (read.stored.pages == 0) return read.fail(error.PagesInvalid);
            // The stored count stands only for the version it was stored with: pages may
            // have been added past an unchanged page 1.
            if (last_modified == null or last_modified != read.stored.last_modified) return read.restart();
            pages = read.stored.pages;
        } else return read.fail(error.PagesInvalid);
        read.pages = pages;
        read.next_page = 2;
        read.last_modified = last_modified;
        return null;
    }

    fn restart(read: *Read) Verdict {
        assert(read.state == .running);
        assert(read.restarts() <= restarts_max);
        if (read.restarts() == restarts_max) return read.fail(error.PagesChanged);
        read.attempt += 1;
        read.pages = 0;
        read.next_page = 1;
        read.asked = .empty;
        read.arrived = .empty;
        read.arrived_count = 0;
        read.last_modified = null;
        read.not_before = read.expires_latest;
        return .restart;
    }

    fn fail(read: *Read, err: Error) Verdict {
        assert(read.state == .running);
        assert(read.arrived_count < read.pages or read.pages == 0 or err == error.PageFailed);
        read.state = .failed;
        return .{ .failed = err };
    }

    pub fn restarts(read: *const Read) u8 {
        assert(read.attempt <= restarts_max);
        assert(read.attempt > 0 or read.not_before == 0);
        return read.attempt;
    }

    /// Nothing is out: the caller may reuse the read's memory.
    pub fn idle(read: *const Read) bool {
        assert(read.out <= out_max);
        assert(read.arrived_count <= read.pages);
        return read.state != .running and read.out == 0;
    }
};

/// Last-Modified as Unix seconds; null when it is missing or can't be read, which never
/// matches another page's.
fn lastModifiedOf(headers: *const answer.Headers) ?i64 {
    const text = headers.last_modified orelse return null;
    const seconds = cache.httpDate(text) catch return null;
    assert(seconds >= 0);
    assert(seconds <= cache.date_max);
    return seconds;
}

/// Reads X-Pages: 1 to `pages_max`, plain digits, at most five of them.
pub fn parsePages(text: []const u8) ?u16 {
    if (text.len == 0 or text.len > 5) return null;
    var value: u32 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return null;
        value = value * 10 + (byte - '0');
    }
    // The last digit read is the value's last digit, and the first its leading one.
    assert(value % 10 == text[text.len - 1] - '0');
    assert(value >= text[0] - '0');
    if (value == 0 or value > pages_max) return null;
    return @intCast(value);
}

comptime {
    assert(out_max >= 1);
    assert(restarts_max < std.math.maxInt(u8));
}

const testing = std.testing;

const lm_a = "Wed, 23 Dec 2026 12:00:00 GMT";
const lm_b = "Wed, 23 Dec 2026 12:05:00 GMT";
const lm_a_s: i64 = 1_798_027_200;

fn reply(status: u16, pages: ?[]const u8, last_modified: ?[]const u8) answer.Response {
    return .{ .status = status, .body = "", .headers = .{ .pages = pages, .last_modified = last_modified } };
}

fn expectHand(verdict: Verdict, last: bool) !void {
    try testing.expectEqual(last, verdict.hand_over.last);
}

test "pages: page 1 goes alone in the caller's lane, then the rest in the background, four at a time" {
    var read: Read = .init(.live, .{});
    const one = read.next(0).?;
    try testing.expectEqual(Ask{ .page = 1, .lane = .live, .attempt = 0, .use_stored = true }, one);
    try testing.expectEqual(@as(?Ask, null), read.next(0));
    try expectHand(read.onAnswer(one, &reply(200, "6", lm_a), 0), false);
    var asks: [5]Ask = undefined;
    for (asks[0..4], 2..) |*ask, number| {
        ask.* = read.next(0).?;
        try testing.expectEqual(@as(u16, @intCast(number)), ask.page);
        try testing.expectEqual(rate.Lane.background, ask.lane);
    }
    try testing.expectEqual(@as(?Ask, null), read.next(0));
    // Out of order: page 4 first frees a place for page 6.
    try expectHand(read.onAnswer(asks[2], &reply(200, "6", lm_a), 0), false);
    asks[4] = read.next(0).?;
    try testing.expectEqual(@as(u16, 6), asks[4].page);
    try testing.expectEqual(@as(?Ask, null), read.next(0));
    for ([_]u32{ 0, 1, 4 }) |at| try expectHand(read.onAnswer(asks[at], &reply(200, null, lm_a), 0), false);
    try expectHand(read.onAnswer(asks[3], &reply(200, null, lm_a), 0), true);
    try testing.expectEqual(State.done, read.state);
    try testing.expect(read.idle());
    try testing.expectEqual(@as(?Ask, null), read.next(0));
}

test "pages: a missing, 0, unreadable or too large X-Pages ends the read" {
    var one: Read = .init(.background, .{});
    try expectHand(one.onAnswer(one.next(0).?, &reply(200, "1", null), 0), true);
    var missing: Read = .init(.background, .{ .pages = 3, .last_modified = lm_a_s });
    try testing.expectEqual(Verdict{ .failed = error.PagesInvalid }, missing.onAnswer(missing.next(0).?, &reply(200, null, lm_a), 0));
    for ([_][]const u8{ "0", "513", "", "1x", "-1", " 2", "100000", "65537" }) |text| {
        var read: Read = .init(.background, .{});
        try testing.expectEqual(Verdict{ .failed = error.PagesInvalid }, read.onAnswer(read.next(0).?, &reply(200, text, lm_a), 0));
        try testing.expect(read.idle());
    }
    var most: Read = .init(.background, .{});
    try expectHand(most.onAnswer(most.next(0).?, &reply(200, "512", lm_a), 0), false);
    try testing.expectEqual(@as(u16, 512), most.pages);
}

test "pages: a 304 for page 1 counts the stored pages unless it names its own" {
    var read: Read = .init(.live, .{ .pages = 3, .last_modified = lm_a_s });
    try expectHand(read.onAnswer(read.next(0).?, &reply(304, null, lm_a), 0), false);
    try testing.expectEqual(@as(u16, 3), read.pages);
    var named: Read = .init(.live, .{ .pages = 3, .last_modified = lm_a_s });
    try expectHand(named.onAnswer(named.next(0).?, &reply(304, "2", lm_a), 0), false);
    try testing.expectEqual(@as(u16, 2), named.pages);
    var none: Read = .init(.live, .{});
    try testing.expectEqual(Verdict{ .failed = error.PagesInvalid }, none.onAnswer(none.next(0).?, &reply(304, null, lm_a), 0));
    var one: Read = .init(.live, .{ .pages = 1, .last_modified = lm_a_s });
    try expectHand(one.onAnswer(one.next(0).?, &reply(304, null, lm_a), 0), true);
    // A stored count past the bound came from bad storage: none is stored.
    var bad: Read = .init(.live, .{ .pages = pages_max + 1, .last_modified = lm_a_s });
    try testing.expectEqual(Verdict{ .failed = error.PagesInvalid }, bad.onAnswer(bad.next(0).?, &reply(304, null, lm_a), 0));
}

test "pages: a 304 for page 1 from another version than the stored count restarts the read" {
    // Pages were added past an unchanged page 1: its Last-Modified moved.
    var moved: Read = .init(.live, .{ .pages = 2, .last_modified = lm_a_s });
    try testing.expectEqual(Verdict.restart, moved.onAnswer(moved.next(0).?, &reply(304, null, lm_b), 0));
    try testing.expectEqual(@as(?Ask, null), moved.next(59));
    const again = moved.next(60).?;
    try testing.expect(!again.use_stored);
    try expectHand(moved.onAnswer(again, &reply(200, "3", lm_b), 0), false);
    try testing.expectEqual(@as(u16, 3), moved.pages);
    var missing: Read = .init(.live, .{ .pages = 2, .last_modified = lm_a_s });
    try testing.expectEqual(Verdict.restart, missing.onAnswer(missing.next(0).?, &reply(304, null, null), 0));
    var unknown: Read = .init(.live, .{ .pages = 2 });
    try testing.expectEqual(Verdict.restart, unknown.onAnswer(unknown.next(0).?, &reply(304, null, lm_a), 0));
}

test "pages: a restart asks nothing before the latest Expires the read was answered with" {
    var read: Read = .init(.live, .{});
    const wall: i64 = lm_a_s;
    const one = read.next(wall).?;
    const later: answer.Response = .{ .status = 200, .body = "", .headers = .{ .pages = "3", .last_modified = lm_a, .expires = "Wed, 23 Dec 2026 12:05:00 GMT" } };
    try expectHand(read.onAnswer(one, &later, wall), false);
    const two = read.next(wall).?;
    const three = read.next(wall).?;
    const sooner: answer.Response = .{ .status = 200, .body = "", .headers = .{ .last_modified = lm_b, .expires = "Wed, 23 Dec 2026 12:01:00 GMT" } };
    try testing.expectEqual(Verdict.restart, read.onAnswer(two, &sooner, wall + 1));
    try testing.expectEqual(@as(?Ask, null), read.next(wall + 299));
    try testing.expectEqual(@as(u16, 1), read.next(wall + 300).?.page);
    try testing.expectEqual(Verdict.stale, read.onError(three));
}

test "pages: a page from another version restarts the read without stored ETags, at most twice" {
    var read: Read = .init(.live, .{});
    var attempt: u8 = 0;
    while (attempt <= restarts_max) : (attempt += 1) {
        // Each attempt waits out the Expires the last one was answered with (none: a minute).
        const wall: i64 = @as(i64, attempt) * cache.expires_default_s;
        try testing.expect(attempt == 0 or read.next(wall - 1) == null);
        const one = read.next(wall).?;
        try testing.expectEqual(attempt, one.attempt);
        try testing.expectEqual(attempt == 0, one.use_stored);
        try expectHand(read.onAnswer(one, &reply(200, "2", lm_a), wall), false);
        const two = read.next(wall).?;
        const verdict = read.onAnswer(two, &reply(200, null, lm_b), wall);
        if (attempt < restarts_max) {
            try testing.expectEqual(Verdict.restart, verdict);
        } else try testing.expectEqual(Verdict{ .failed = error.PagesChanged }, verdict);
    }
    try testing.expectEqual(restarts_max, read.restarts());
    try testing.expect(read.idle());
}

test "pages: a missing or unreadable Last-Modified on either side is another version" {
    var first_missing: Read = .init(.live, .{});
    try expectHand(first_missing.onAnswer(first_missing.next(0).?, &reply(200, "2", null), 0), false);
    try testing.expectEqual(Verdict.restart, first_missing.onAnswer(first_missing.next(0).?, &reply(200, null, lm_a), 0));
    var unreadable: Read = .init(.live, .{});
    try expectHand(unreadable.onAnswer(unreadable.next(0).?, &reply(200, "2", "yesterday"), 0), false);
    try testing.expectEqual(Verdict.restart, unreadable.onAnswer(unreadable.next(0).?, &reply(200, null, "yesterday"), 0));
    // Compared as times, not as text.
    var spelled: Read = .init(.live, .{});
    try expectHand(spelled.onAnswer(spelled.next(0).?, &reply(200, "2", lm_a), 0), false);
    try expectHand(spelled.onAnswer(spelled.next(0).?, &reply(200, null, "Mon, 23 Dec 2026 12:00:00 GMT"), 0), true);
}

test "pages: a missing Last-Modified past page 1 is another version" {
    var read: Read = .init(.live, .{});
    try expectHand(read.onAnswer(read.next(0).?, &reply(200, "2", null), 0), false);
    try testing.expectEqual(Verdict.restart, read.onAnswer(read.next(0).?, &reply(200, null, null), 0));
    var other: Read = .init(.live, .{});
    try expectHand(other.onAnswer(other.next(0).?, &reply(200, "2", lm_a), 0), false);
    try testing.expectEqual(Verdict.restart, other.onAnswer(other.next(0).?, &reply(200, null, null), 0));
}

test "pages: answers from before a restart are dropped, and still free their place" {
    var read: Read = .init(.live, .{});
    try expectHand(read.onAnswer(read.next(0).?, &reply(200, "5", lm_a), 0), false);
    const two = read.next(0).?;
    const three = read.next(0).?;
    const four = read.next(0).?;
    try testing.expectEqual(Verdict.restart, read.onAnswer(two, &reply(200, null, lm_b), 0));
    try testing.expectEqual(@as(u16, 2), read.out);
    const again = read.next(60).?;
    try testing.expectEqual(@as(u16, 1), again.page);
    try testing.expectEqual(@as(?Ask, null), read.next(60));
    try testing.expectEqual(Verdict.stale, read.onAnswer(three, &reply(200, null, lm_a), 0));
    try testing.expectEqual(Verdict.stale, read.onError(four));
    try expectHand(read.onAnswer(again, &reply(200, "1", lm_b), 0), true);
    try testing.expect(read.idle());
}

test "pages: an error or an unexpected status ends the read, and later answers are stale" {
    var read: Read = .init(.background, .{});
    try expectHand(read.onAnswer(read.next(0).?, &reply(200, "3", lm_a), 0), false);
    const two = read.next(0).?;
    const three = read.next(0).?;
    try testing.expectEqual(Verdict{ .failed = error.PageFailed }, read.onError(two));
    try testing.expect(!read.idle());
    try testing.expectEqual(@as(?Ask, null), read.next(0));
    try testing.expectEqual(Verdict.stale, read.onAnswer(three, &reply(200, null, lm_a), 0));
    try testing.expect(read.idle());
    for ([_]u16{ 404, 403, 500, 204 }) |status| {
        var other: Read = .init(.live, .{});
        try testing.expectEqual(Verdict{ .failed = error.PageFailed }, other.onAnswer(other.next(0).?, &reply(status, "1", lm_a), 0));
    }
    // A 304 to a request that sent no ETag is not an answer to trust.
    var restarted: Read = .init(.live, .{});
    try expectHand(restarted.onAnswer(restarted.next(0).?, &reply(200, "2", lm_a), 0), false);
    try testing.expectEqual(Verdict.restart, restarted.onAnswer(restarted.next(0).?, &reply(200, null, lm_b), 0));
    try testing.expectEqual(Verdict{ .failed = error.PageFailed }, restarted.onAnswer(restarted.next(60).?, &reply(304, "2", lm_a), 0));
}

test "pages: X-Pages reads plain digits from 1 to 512" {
    try testing.expectEqual(@as(?u16, 1), parsePages("1"));
    try testing.expectEqual(@as(?u16, 512), parsePages("512"));
    try testing.expectEqual(@as(?u16, 7), parsePages("00007"));
    try testing.expectEqual(@as(?u16, null), parsePages("000007"));
    try testing.expectEqual(@as(?u16, null), parsePages("99999"));
}
