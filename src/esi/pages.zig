//! Paged reads (roadmap core 25): one read of a paged route, page by page, never handing
//! a caller a mix of two versions as one read.
//!
//! Page 1 goes first, in the caller's lane; its X-Pages says how many pages there are
//! (at most `esi_pages_max`). The others go as background requests, at most
//! `esi_page_reads_out_max` out at once for one read, and each page is handed over as it
//! arrives. Every page's Last-Modified must equal page 1's: if one differs or is missing,
//! the read starts over with no stored ETags, at most `esi_page_restarts_max` times, then
//! ends with `error.PagesChanged`. A caller treats what it was handed as one read only
//! once `last` says the read is whole; a restart tells it to drop what it was handed.
//!
//! X-Pages: missing, 0, unreadable or past `esi_pages_max` ends the read with
//! `error.PagesInvalid` rather than guess a count and hand over part of a read as whole.
//! A 304 for page 1 without X-Pages counts the pages the caller stored with page 1's row.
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

pub const pages_max = route.pages_max;
pub const out_max = constants.esi_page_reads_out_max;
pub const restarts_max = constants.esi_page_restarts_max;
pub const last_modified_size_max = constants.esi_last_modified_size_max;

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

pub const Read = struct {
    lane: rate.Lane,
    /// Page 1's X-Pages from the caller's stored row, for a 304 without one.
    stored_pages: u16,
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
    last_modified: [last_modified_size_max]u8 = @splat(0),
    last_modified_len: u8 = 0,

    pub fn init(lane: rate.Lane, stored_pages: u16) Read {
        assert(stored_pages <= pages_max);
        const read: Read = .{ .lane = lane, .stored_pages = stored_pages };
        assert(read.next_page == 1 and read.out == 0);
        return read;
    }

    /// The next page to queue, or null when none may go now.
    pub fn next(read: *Read) ?Ask {
        assert(read.out <= out_max);
        assert(read.next_page >= 1);
        if (read.state != .running or read.out == out_max) return null;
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
        read.state = .failed;
        return .{ .failed = error.PageFailed };
    }

    /// The answer to `ask`.
    pub fn onAnswer(read: *Read, ask: Ask, response: *const answer.Response) Verdict {
        assert(read.out > 0);
        assert(ask.page >= 1 and ask.page <= pages_max);
        read.out -= 1;
        if (read.state != .running or ask.attempt != read.attempt) return .stale;
        assert(read.asked.isSet(ask.page) and !read.arrived.isSet(ask.page));
        const unchanged_ok = ask.use_stored and response.status == 304;
        if (response.status != 200 and !unchanged_ok) return read.fail(error.PageFailed);
        if (ask.page == 1) {
            if (read.first(response)) |err| return read.fail(err);
        } else if (!read.sameVersion(response.headers.last_modified)) {
            return read.restart();
        }
        read.arrived.set(ask.page);
        read.arrived_count += 1;
        assert(read.arrived_count <= read.pages);
        const last = read.arrived_count == read.pages;
        if (last) read.state = .done;
        return .{ .hand_over = .{ .last = last } };
    }

    /// Takes page 1's count and Last-Modified; returns the error that ends the read.
    fn first(read: *Read, response: *const answer.Response) ?Error {
        assert(read.pages == 0);
        assert(read.next_page == 1);
        const fallback: u16 = if (response.status == 304) read.stored_pages else 0;
        const pages = if (response.headers.pages) |text| parsePages(text) orelse return error.PagesInvalid else fallback;
        if (pages == 0) return error.PagesInvalid;
        read.pages = pages;
        read.next_page = 2;
        read.last_modified_len = 0;
        if (response.headers.last_modified) |text| {
            if (text.len <= last_modified_size_max) {
                @memcpy(read.last_modified[0..text.len], text);
                read.last_modified_len = @intCast(text.len);
            }
        }
        return null;
    }

    /// A page's Last-Modified matches page 1's; missing on either side never matches.
    fn sameVersion(read: *const Read, last_modified: ?[]const u8) bool {
        assert(read.pages > 1);
        assert(read.arrived.isSet(1));
        const text = last_modified orelse return false;
        if (read.last_modified_len == 0) return false;
        return std.mem.eql(u8, text, read.last_modified[0..read.last_modified_len]);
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
        read.last_modified_len = 0;
        return .restart;
    }

    fn fail(read: *Read, err: Error) Verdict {
        assert(read.state == .running);
        assert(read.out < out_max);
        read.state = .failed;
        return .{ .failed = err };
    }

    pub fn restarts(read: *const Read) u8 {
        assert(read.attempt <= restarts_max);
        return read.attempt;
    }

    /// Nothing is out: the caller may reuse the read's memory.
    pub fn idle(read: *const Read) bool {
        assert(read.out <= out_max);
        assert(read.arrived_count <= read.pages);
        return read.state != .running and read.out == 0;
    }
};

/// Reads X-Pages: 1 to `pages_max`, plain digits, at most five of them.
pub fn parsePages(text: []const u8) ?u16 {
    if (text.len == 0 or text.len > 5) return null;
    var value: u32 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return null;
        value = value * 10 + (byte - '0');
    }
    assert(value <= 99_999);
    if (value == 0 or value > pages_max) return null;
    const pages: u16 = @intCast(value);
    assert(pages >= 1);
    return pages;
}

comptime {
    assert(out_max >= 1);
    assert(restarts_max < std.math.maxInt(u8));
    assert(last_modified_size_max <= std.math.maxInt(u8));
}

const testing = std.testing;

const lm_a = "Wed, 23 Dec 2026 12:00:00 GMT";
const lm_b = "Wed, 23 Dec 2026 12:05:00 GMT";

fn reply(status: u16, pages: ?[]const u8, last_modified: ?[]const u8) answer.Response {
    return .{ .status = status, .body = "", .headers = .{ .pages = pages, .last_modified = last_modified } };
}

fn expectHand(verdict: Verdict, last: bool) !void {
    try testing.expectEqual(last, verdict.hand_over.last);
}

test "pages: page 1 goes alone in the caller's lane, then the rest in the background, four at a time" {
    var read: Read = .init(.live, 0);
    const one = read.next().?;
    try testing.expectEqual(Ask{ .page = 1, .lane = .live, .attempt = 0, .use_stored = true }, one);
    try testing.expectEqual(@as(?Ask, null), read.next());
    try expectHand(read.onAnswer(one, &reply(200, "6", lm_a)), false);
    var asks: [5]Ask = undefined;
    for (asks[0..4], 2..) |*ask, number| {
        ask.* = read.next().?;
        try testing.expectEqual(@as(u16, @intCast(number)), ask.page);
        try testing.expectEqual(rate.Lane.background, ask.lane);
    }
    try testing.expectEqual(@as(?Ask, null), read.next());
    // Out of order: page 4 first frees a place for page 6.
    try expectHand(read.onAnswer(asks[2], &reply(200, "6", lm_a)), false);
    asks[4] = read.next().?;
    try testing.expectEqual(@as(u16, 6), asks[4].page);
    try testing.expectEqual(@as(?Ask, null), read.next());
    for ([_]u32{ 0, 1, 4 }) |at| try expectHand(read.onAnswer(asks[at], &reply(200, null, lm_a)), false);
    try expectHand(read.onAnswer(asks[3], &reply(200, null, lm_a)), true);
    try testing.expectEqual(State.done, read.state);
    try testing.expect(read.idle());
    try testing.expectEqual(@as(?Ask, null), read.next());
}

test "pages: a missing, 0, unreadable or too large X-Pages ends the read" {
    var one: Read = .init(.background, 0);
    try expectHand(one.onAnswer(one.next().?, &reply(200, "1", null)), true);
    var missing: Read = .init(.background, 3);
    try testing.expectEqual(Verdict{ .failed = error.PagesInvalid }, missing.onAnswer(missing.next().?, &reply(200, null, lm_a)));
    for ([_][]const u8{ "0", "513", "", "1x", "-1", " 2", "100000", "65537" }) |text| {
        var read: Read = .init(.background, 0);
        try testing.expectEqual(Verdict{ .failed = error.PagesInvalid }, read.onAnswer(read.next().?, &reply(200, text, lm_a)));
        try testing.expect(read.idle());
    }
    var most: Read = .init(.background, 0);
    try expectHand(most.onAnswer(most.next().?, &reply(200, "512", lm_a)), false);
    try testing.expectEqual(@as(u16, 512), most.pages);
}

test "pages: a 304 for page 1 counts the stored pages unless it names its own" {
    var read: Read = .init(.live, 3);
    try expectHand(read.onAnswer(read.next().?, &reply(304, null, lm_a)), false);
    try testing.expectEqual(@as(u16, 3), read.pages);
    var named: Read = .init(.live, 3);
    try expectHand(named.onAnswer(named.next().?, &reply(304, "2", lm_a)), false);
    try testing.expectEqual(@as(u16, 2), named.pages);
    var none: Read = .init(.live, 0);
    try testing.expectEqual(Verdict{ .failed = error.PagesInvalid }, none.onAnswer(none.next().?, &reply(304, null, lm_a)));
    var one: Read = .init(.live, 1);
    try expectHand(one.onAnswer(one.next().?, &reply(304, null, null)), true);
}

test "pages: a page from another version restarts the read without stored ETags, at most twice" {
    var read: Read = .init(.live, 0);
    var attempt: u8 = 0;
    while (attempt <= restarts_max) : (attempt += 1) {
        const one = read.next().?;
        try testing.expectEqual(attempt, one.attempt);
        try testing.expectEqual(attempt == 0, one.use_stored);
        try expectHand(read.onAnswer(one, &reply(200, "2", lm_a)), false);
        const two = read.next().?;
        const verdict = read.onAnswer(two, &reply(200, null, lm_b));
        if (attempt < restarts_max) {
            try testing.expectEqual(Verdict.restart, verdict);
        } else try testing.expectEqual(Verdict{ .failed = error.PagesChanged }, verdict);
    }
    try testing.expectEqual(restarts_max, read.restarts());
    try testing.expect(read.idle());
}

test "pages: a missing Last-Modified past page 1 is another version" {
    var read: Read = .init(.live, 0);
    try expectHand(read.onAnswer(read.next().?, &reply(200, "2", null)), false);
    try testing.expectEqual(Verdict.restart, read.onAnswer(read.next().?, &reply(200, null, null)));
    var other: Read = .init(.live, 0);
    try expectHand(other.onAnswer(other.next().?, &reply(200, "2", lm_a)), false);
    try testing.expectEqual(Verdict.restart, other.onAnswer(other.next().?, &reply(200, null, null)));
}

test "pages: answers from before a restart are dropped, and still free their place" {
    var read: Read = .init(.live, 0);
    try expectHand(read.onAnswer(read.next().?, &reply(200, "5", lm_a)), false);
    const two = read.next().?;
    const three = read.next().?;
    const four = read.next().?;
    try testing.expectEqual(Verdict.restart, read.onAnswer(two, &reply(200, null, lm_b)));
    try testing.expectEqual(@as(u16, 2), read.out);
    const again = read.next().?;
    try testing.expectEqual(@as(u16, 1), again.page);
    try testing.expectEqual(@as(?Ask, null), read.next());
    try testing.expectEqual(Verdict.stale, read.onAnswer(three, &reply(200, null, lm_a)));
    try testing.expectEqual(Verdict.stale, read.onError(four));
    try expectHand(read.onAnswer(again, &reply(200, "1", lm_b)), true);
    try testing.expect(read.idle());
}

test "pages: an error or an unexpected status ends the read, and later answers are stale" {
    var read: Read = .init(.background, 0);
    try expectHand(read.onAnswer(read.next().?, &reply(200, "3", lm_a)), false);
    const two = read.next().?;
    const three = read.next().?;
    try testing.expectEqual(Verdict{ .failed = error.PageFailed }, read.onError(two));
    try testing.expect(!read.idle());
    try testing.expectEqual(@as(?Ask, null), read.next());
    try testing.expectEqual(Verdict.stale, read.onAnswer(three, &reply(200, null, lm_a)));
    try testing.expect(read.idle());
    for ([_]u16{ 404, 403, 500, 204 }) |status| {
        var other: Read = .init(.live, 0);
        try testing.expectEqual(Verdict{ .failed = error.PageFailed }, other.onAnswer(other.next().?, &reply(status, "1", lm_a)));
    }
    // A 304 to a request that sent no ETag is not an answer to trust.
    var restarted: Read = .init(.live, 0);
    try expectHand(restarted.onAnswer(restarted.next().?, &reply(200, "2", lm_a)), false);
    try testing.expectEqual(Verdict.restart, restarted.onAnswer(restarted.next().?, &reply(200, null, lm_b)));
    try testing.expectEqual(Verdict{ .failed = error.PageFailed }, restarted.onAnswer(restarted.next().?, &reply(304, "2", lm_a)));
}

test "pages: X-Pages reads plain digits from 1 to 512" {
    try testing.expectEqual(@as(?u16, 1), parsePages("1"));
    try testing.expectEqual(@as(?u16, 512), parsePages("512"));
    try testing.expectEqual(@as(?u16, 7), parsePages("00007"));
    try testing.expectEqual(@as(?u16, null), parsePages("000007"));
    try testing.expectEqual(@as(?u16, null), parsePages("99999"));
}
