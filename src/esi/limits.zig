//! ESI's rate limits (roadmap core 23 and core 24): what may go now, learned from each
//! answer's headers, and whether a failed request is tried again.
//!
//! Job:
//!   Keep one token bucket per rate-limit group (X-Ratelimit-Group) and caller: the
//!   character whose token was sent, or the server itself (caller 0) on a public route.
//!   The table holds `esi_rate_limit_buckets_max` buckets; when it is full, the bucket used
//!   longest ago with nothing out goes (one that is closed only when none is open), and is
//!   learned again from its next answer.
//!
//!   A route's group is unknown until an answer names it, and remembered from then on.
//!   Until then only one request for that route is out at a time, and every bucket keeps
//!   `reserve` tokens aside for each such probe out, since it may land on any of them; for
//!   the same reason a probe goes only while each of its caller's buckets has room for it. A
//!   2xx or 3xx without a group marks an unknown route as having no bucket; a route
//!   already known keeps its group when a header goes missing.
//!
//!   Each answer costs its bucket: 2 tokens for a 2xx, 1 for a 3xx, 5 for a 4xx other
//!   than 429, none for a 5xx. The client keeps its own estimate of the tokens left: each
//!   answer takes its cost off, X-Ratelimit-Remaining (and Limit less Used) can only lower
//!   it, since answers come in any order, and once a whole window has passed since the
//!   last request or answer with nothing out, every token spent in it has come back, so
//!   the estimate is the limit again. A request goes only while `reserve` tokens are left
//!   for it and for each one already out on its bucket; a background one also leaves a
//!   quarter of the bucket for live ones. A bucket whose limit was never read lets one
//!   request out at a time. A header that is missing or can't be read changes nothing and
//!   is counted.
//!
//!   A 429 closes its bucket for Retry-After seconds (1 to 3,600; 60 when it can't be
//!   read); once it opens, one request goes alone, and its answer says what is left (an
//!   answer that says nothing leaves the bucket empty until a whole quiet window passes).
//!   On a route without a bucket a 429 stops every request instead. The older error
//!   limit: at `esi_error_limit_floor` or below in X-ESI-Error-Limit-Remain, or on a 420,
//!   every request waits until X-ESI-Error-Limit-Reset has passed (60 seconds when it
//!   can't be read). A 520 makes that route wait 60 seconds for that character.
//!
//!   Retries (`next`): a 5xx or no answer is tried again up to `esi_retries_max` times
//!   after 1, 4 and 16 seconds in the background, once after 1 second when live; a 429 or
//!   420 is tried again once its wait ends. Never past the deadline. Every other answer,
//!   401 and 403 included, goes to the caller.
//!
//! Inputs:
//!   The route, caller and lane of each request; each answer's status and headers; the
//!   monotonic time.
//!
//! Outputs:
//!   Whether a request may go; retry decisions; `counts`.
//!
//! Limits (src/constants.zig):
//!   esi_rate_limit_buckets_max, esi_rate_limit_groups_max, esi_route_waits_max,
//!   esi_error_limit_floor, esi_retries_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const route = @import("route.zig");
const answer = @import("answer.zig");

pub const buckets_max = constants.esi_rate_limit_buckets_max;
pub const groups_max = constants.esi_rate_limit_groups_max;
pub const waits_max = constants.esi_route_waits_max;
pub const error_limit_floor = constants.esi_error_limit_floor;
pub const retries_max = constants.esi_retries_max;

/// Tokens a request needs left for itself: the most one answer costs.
pub const reserve: u32 = 5;
/// The longest group name kept.
pub const group_name_max: u32 = 64;
/// Hash index slots: twice the buckets, so a probe always finds an empty slot.
pub const index_size: u32 = buckets_max * 2;
/// Seconds a 429 closes its bucket, or a 420 stops everything, when its header can't be read.
pub const wait_default_s: u64 = 60;
/// The longest wait any header can ask for.
pub const wait_max_s: u64 = 3_600;
/// How long a 520 makes its route wait for its caller.
pub const route_wait_ns: u64 = 60 * std.time.ns_per_s;
/// The longest window a Limit header may name: one day.
pub const window_max_s: u64 = 24 * 3_600;

/// Seconds before each background retry.
const background_delays_s = [_]u64{ 1, 4, 16 };
/// Seconds before a live request's one retry.
const live_delay_s: u64 = 1;

const none: u16 = std.math.maxInt(u16);
const route_count = std.enums.values(route.Route).len;
/// `route_group` values above the groups.
const route_unknown: u8 = std.math.maxInt(u8);
const route_no_bucket: u8 = std.math.maxInt(u8) - 1;

comptime {
    assert(background_delays_s.len == retries_max);
    assert(groups_max < route_no_bucket);
    // `evictee` always finds a bucket with nothing out.
    assert(constants.esi_requests_out_max < buckets_max);
    assert(@sizeOf(Limits) <= @as(usize, buckets_max) * constants.esi_rate_limit_bucket_size);
    assert(std.math.isPowerOfTwo(index_size));
    assert(index_size < none);
    assert(group_name_max <= std.math.maxInt(u8));
}

pub const Lane = enum(u1) { live, background };

/// A Limit header: a count of tokens per window.
pub const Window = struct { count: u32, window_ns: u64 };

/// What a request holds while it is out, handed back with its answer.
pub const Charge = struct {
    bucket: u16 = none,
    probe: bool = false,
    /// Sent once a 429's wait had ended: its answer says what is left.
    reopened: bool = false,

    /// `bucket` when the request holds none.
    pub const no_bucket: u16 = none;
};

/// What to do with an answer: hand it to the caller, or try again from a time on.
pub const Next = union(enum) {
    deliver,
    /// A retry that counts toward `esi_retries_max`.
    retry_counted: u64,
    /// A retry once a 429 or 420 wait ends; the wait itself holds the request back.
    retry_after_wait: u64,
};

pub const Counts = struct {
    /// Headers missing where they were to be read: Limit, Remaining and Used on a bucketed
    /// route, Retry-After and the error limit's reset where a wait needs them.
    header_missing: u64 = 0,
    /// Headers that were there but couldn't be read.
    header_bad: u64 = 0,
    /// 429s.
    closed: u64 = 0,
    /// Times the error limit or a 420 stopped every request.
    error_stops: u64 = 0,
    /// 520s.
    route_waits: u64 = 0,
    /// Route waits that gave way to a newer one in a full table.
    waits_overwritten: u64 = 0,
    /// Buckets dropped from a full table.
    evicted: u64 = 0,
    /// Group names refused because the group table was full.
    groups_full: u64 = 0,
};

const Bucket = struct {
    caller: u64 = 0,
    window_ns: u64 = 0,
    /// The last time a request went or an answer came on this bucket.
    active_ns: u64 = 0,
    closed_until: u64 = 0,
    last_used: u64 = 0,
    /// Zero until a Limit header is read.
    limit: u32 = 0,
    estimate: u32 = 0,
    out: u16 = 0,
    group: u8 = 0,
    /// A 429 closed the bucket: once it opens, one request at a time goes, and the next
    /// answer's headers are taken as they come.
    reopening: bool = false,
};

comptime {
    assert(@sizeOf(Bucket) <= constants.esi_rate_limit_bucket_size);
}

const RouteWait = struct { until: u64 = 0, caller: u64 = 0, route: route.Route = .affiliation };

/// The caller a request's bucket belongs to: the character whose token goes with it, or 0.
pub fn callerOf(params: route.Params) u64 {
    const info = route.Route.info(params.route);
    assert(!info.token or params.subject > 0);
    assert(info.token or params.token == null);
    return if (info.token) params.subject else 0;
}

/// Plain decimal digits, one to nine of them.
pub fn parseCount(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 9) return null;
    var value: u32 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return null;
        value = value * 10 + (byte - '0');
    }
    assert(value < 1_000_000_000);
    assert(text.len == 9 or value < std.math.pow(u32, 10, @intCast(text.len)));
    return value;
}

/// A Limit header such as "150/15m": a count of at least 1, a slash, then a number of
/// minutes ("m") or hours ("h") of at least 1, the window at most a day.
pub fn parseLimit(text: []const u8) ?Window {
    const slash = std.mem.findScalar(u8, text, '/') orelse return null;
    const count = parseCount(text[0..slash]) orelse return null;
    const span = text[slash + 1 ..];
    if (count == 0 or span.len < 2) return null;
    const unit_s: u64 = switch (span[span.len - 1]) {
        'm' => 60,
        'h' => 3_600,
        else => return null,
    };
    const amount = parseCount(span[0 .. span.len - 1]) orelse return null;
    if (amount == 0 or amount > window_max_s / unit_s) return null;
    const window_s = amount * unit_s;
    assert(window_s >= 60 and window_s <= window_max_s);
    assert(count > 0);
    return .{ .count = count, .window_ns = window_s * std.time.ns_per_s };
}

/// A wait in whole seconds (Retry-After or X-ESI-Error-Limit-Reset), held to 1 second
/// to an hour; 60 seconds when it is missing or not plain digits.
pub fn waitNs(text: ?[]const u8) u64 {
    const digits = text orelse return wait_default_s * std.time.ns_per_s;
    if (digits.len == 0) return wait_default_s * std.time.ns_per_s;
    for (digits) |byte| {
        if (byte < '0' or byte > '9') return wait_default_s * std.time.ns_per_s;
    }
    // All digits: past the leading zeros, anything over nine of them is far past the hour.
    const zeros = std.mem.findNone(u8, digits, "0") orelse digits.len;
    const value = if (zeros == digits.len) 0 else parseCount(digits[zeros..]);
    const seconds: u64 = @min(wait_max_s, @max(1, @as(u64, value orelse wait_max_s)));
    assert(seconds >= 1 and seconds <= wait_max_s);
    assert(value != null or digits.len - zeros > 9);
    return seconds * std.time.ns_per_s;
}

/// Tokens an answer costs its bucket.
pub fn cost(status: u16) u32 {
    assert(status >= 100 and status <= 999);
    const result: u32 = switch (status) {
        200...299 => 2,
        300...399 => 1,
        429 => 0,
        400...428, 430...499 => 5,
        else => 0,
    };
    assert(result <= reserve);
    return result;
}

/// Whether to hand an answer (`status`, or null when none came) to the caller or try
/// again, given the retries already made.
pub fn next(lane: Lane, status: ?u16, retries: u32, now: u64, deadline: u64) Next {
    assert(retries <= retries_max);
    assert(status == null or (status.? >= 100 and status.? <= 999));
    if (now >= deadline) return .deliver;
    if (status) |code| {
        if (code == 429 or code == 420) return .{ .retry_after_wait = now };
        // A 520 holds its route for a minute: try again then, without spending a retry.
        if (code == 520) {
            const at = now + route_wait_ns;
            return if (at < deadline) .{ .retry_after_wait = at } else .deliver;
        }
        if (code < 500 or code > 599) return .deliver;
    }
    const allowed: u32 = if (lane == .live) 1 else retries_max;
    if (retries >= allowed) return .deliver;
    const delay_s = if (lane == .live) live_delay_s else background_delays_s[retries];
    const at = now + delay_s * std.time.ns_per_s;
    if (at >= deadline) return .deliver;
    return .{ .retry_counted = at };
}

fn hash(group: u8, caller: u64) u32 {
    var h = caller ^ (@as(u64, group) << 56);
    h ^= h >> 33;
    h *%= 0xff51afd7ed558ccd;
    h ^= h >> 33;
    const slot: u32 = @intCast(h & (index_size - 1));
    assert(slot < index_size);
    assert(index_size > buckets_max);
    return slot;
}

pub const Limits = struct {
    buckets: [buckets_max]Bucket,
    index: [index_size]u16,
    buckets_len: u32,
    route_group: [route_count]u8,
    probe_out: [route_count]bool,
    probes_out: u32,
    group_names: [groups_max][group_name_max]u8,
    group_lens: [groups_max]u8,
    groups_len: u32,
    /// Every request waits until this time.
    error_until: u64,
    waits: [waits_max]RouteWait,
    waits_len: u32,
    counts: Counts,

    /// Sets up the table in place: it is too large to copy. Startup only.
    pub fn init(self: *Limits) void {
        self.buckets = @splat(.{});
        self.index = @splat(none);
        self.buckets_len = 0;
        self.route_group = @splat(route_unknown);
        self.probe_out = @splat(false);
        self.probes_out = 0;
        self.group_lens = @splat(0);
        self.groups_len = 0;
        self.error_until = 0;
        self.waits = @splat(.{});
        self.waits_len = 0;
        self.counts = .{};
        assert(self.index[index_size - 1] == none);
        assert(self.route_group[route_count - 1] == route_unknown);
    }

    /// Whether a request for `r` from `caller` in `lane` may go now.
    pub fn allowed(self: *Limits, r: route.Route, caller: u64, lane: Lane, now: u64) bool {
        assert(self.probes_out <= route_count);
        assert(self.buckets_len <= buckets_max);
        if (now < self.error_until) return false;
        if (self.waiting(r, caller, now)) return false;
        const group = self.route_group[@backingInt(r)];
        if (group == route_unknown) return !self.probe_out[@backingInt(r)] and self.probeRoom(caller, now);
        if (group == route_no_bucket) return true;
        // A bucket not yet in the table has nothing out.
        const slot = self.find(group, caller) orelse return true;
        const bucket = &self.buckets[slot];
        if (now < bucket.closed_until) return false;
        refresh(bucket, now);
        if (bucket.limit == 0 or bucket.reopening) return bucket.out == 0 and self.probes_out == 0;
        const need = reserve * (@as(u32, bucket.out) + 1 + self.probes_out);
        if (bucket.estimate < need) return false;
        if (lane == .background and bucket.estimate - need < bucket.limit / 4) return false;
        return true;
    }

    /// Whether every bucket of `caller` has room for one more probe: it may land on any of
    /// them. A bucket whose limit was never read says nothing; one that is empty, or closed
    /// by a 429, has room again once a whole quiet window has passed.
    fn probeRoom(self: *Limits, caller: u64, now: u64) bool {
        assert(self.groups_len <= groups_max);
        assert(self.probes_out < route_count);
        for (0..self.groups_len) |group| {
            const slot = self.find(@intCast(group), caller) orelse continue;
            const bucket = &self.buckets[slot];
            // A limit under one reserve never has room, and must not hold probes forever.
            if (bucket.limit < reserve) continue;
            refresh(bucket, now);
            if (bucket.estimate < reserve * (@as(u32, bucket.out) + 1 + self.probes_out)) return false;
        }
        return true;
    }

    /// A request for `r` from `caller` went out; its answer hands the charge back.
    pub fn onSend(self: *Limits, r: route.Route, caller: u64, now: u64) Charge {
        const group = self.route_group[@backingInt(r)];
        assert(now >= self.error_until);
        if (group == route_unknown) {
            assert(!self.probe_out[@backingInt(r)]);
            self.probe_out[@backingInt(r)] = true;
            self.probes_out += 1;
            return .{ .probe = true };
        }
        if (group == route_no_bucket) return .{};
        const slot = self.obtain(group, caller, now);
        const bucket = &self.buckets[slot];
        assert(bucket.out < std.math.maxInt(u16));
        bucket.out += 1;
        bucket.active_ns = now;
        bucket.last_used = now;
        return .{ .bucket = slot, .reopened = bucket.reopening };
    }

    /// No answer came, or it couldn't be read: hands the charge back and learns nothing,
    /// but ESI may still have handled the request, so its bucket takes the most an answer
    /// costs, as of now.
    pub fn onFailure(self: *Limits, charge: Charge, r: route.Route, caller: u64, now: u64) void {
        assert(!(charge.probe and charge.bucket != none));
        assert(charge.bucket == none or charge.bucket < self.buckets_len);
        self.release(charge, r);
        // A probe's bucket is unknown: any of its caller's may have paid.
        if (charge.probe) self.chargeCaller(caller, reserve, now);
        if (charge.bucket == none) return;
        const bucket = &self.buckets[charge.bucket];
        bucket.estimate -|= reserve;
        bucket.active_ns = @max(bucket.active_ns, now);
    }

    /// Learns everything `response` tells about the limits, and hands the charge back.
    pub fn onAnswer(self: *Limits, charge: Charge, r: route.Route, caller: u64, response: *const answer.Response, now: u64) void {
        assert(response.status >= 100 and response.status <= 999);
        assert(!(charge.probe and charge.bucket != none));
        self.release(charge, r);
        self.learnGroup(r, response);
        self.errorLimit(response, now);
        if (response.status == 520) self.addWait(r, caller, now);
        const group = self.route_group[@backingInt(r)];
        if (charge.probe and group == route_unknown) self.chargeCaller(caller, cost(response.status), now);
        if (group == route_unknown or group == route_no_bucket) {
            // A 429 with no bucket to close stops every request instead.
            if (response.status == 429) {
                self.error_until = @max(self.error_until, now + self.readWait(response.headers.retry_after));
                self.counts.closed += 1;
            }
            return;
        }
        const slot = self.obtain(group, caller, now);
        self.update(&self.buckets[slot], charge, response, now);
    }

    /// Checks the table against itself. For tests and the simulator.
    pub fn checkInvariants(self: *const Limits) void {
        var probes: u32 = 0;
        for (self.probe_out) |out| probes += @intFromBool(out);
        assert(probes == self.probes_out);
        var indexed: u32 = 0;
        for (self.index) |slot| {
            if (slot == none) continue;
            indexed += 1;
            assert(slot < self.buckets_len);
        }
        assert(indexed == self.buckets_len);
        for (self.buckets[0..self.buckets_len], 0..) |*bucket, slot| {
            assert(self.find(bucket.group, bucket.caller).? == slot);
            assert(bucket.group < self.groups_len);
            assert(bucket.limit == 0 or bucket.estimate <= bucket.limit);
        }
        assert(self.waits_len <= waits_max);
        assert(self.groups_len <= groups_max);
    }

    /// Marks a route as known to have no bucket, as a 2xx without a group would. For tests.
    pub fn assumeNoBucket(self: *Limits, r: route.Route) void {
        assert(!self.probe_out[@backingInt(r)]);
        assert(self.route_group[@backingInt(r)] == route_unknown);
        self.route_group[@backingInt(r)] = route_no_bucket;
    }

    /// The total requests out on every bucket. For tests and the simulator.
    pub fn bucketOut(self: *const Limits) u32 {
        var out: u32 = 0;
        for (self.buckets[0..self.buckets_len]) |*bucket| out += bucket.out;
        assert(out <= self.buckets_len * @as(u32, std.math.maxInt(u16)));
        assert(self.buckets_len <= buckets_max);
        return out;
    }

    /// Takes `tokens` from every bucket of `caller`, as of now: for a probe whose answer
    /// didn't say which bucket paid.
    fn chargeCaller(self: *Limits, caller: u64, tokens: u32, now: u64) void {
        assert(tokens <= reserve);
        assert(self.buckets_len <= buckets_max);
        for (self.buckets[0..self.buckets_len]) |*bucket| {
            if (bucket.caller != caller) continue;
            bucket.estimate -|= tokens;
            bucket.active_ns = @max(bucket.active_ns, now);
        }
    }

    fn release(self: *Limits, charge: Charge, r: route.Route) void {
        if (charge.probe) {
            assert(self.probe_out[@backingInt(r)]);
            assert(self.probes_out > 0);
            self.probe_out[@backingInt(r)] = false;
            self.probes_out -= 1;
        }
        if (charge.bucket != none) {
            const bucket = &self.buckets[charge.bucket];
            assert(bucket.out > 0);
            bucket.out -= 1;
        }
    }

    /// Once a whole window has passed since the last request or answer with nothing out,
    /// every token spent in it has come back.
    fn refresh(bucket: *Bucket, now: u64) void {
        assert(bucket.limit == 0 or bucket.window_ns > 0);
        assert(now >= bucket.active_ns);
        if (bucket.limit == 0 or bucket.out > 0) return;
        if (now -| bucket.active_ns >= bucket.window_ns) bucket.estimate = bucket.limit;
    }

    fn learnGroup(self: *Limits, r: route.Route, response: *const answer.Response) void {
        const known = self.route_group[@backingInt(r)];
        assert(known < self.groups_len or known >= route_no_bucket);
        assert(self.groups_len <= groups_max);
        if (response.headers.ratelimit_group) |name| {
            if (self.intern(name)) |group| self.route_group[@backingInt(r)] = group;
            return;
        }
        // A route without a bucket reports the older error limit instead; an answer with
        // neither header teaches nothing.
        const legacy = response.headers.error_limit_remain != null;
        if (known == route_unknown and legacy and response.status >= 200 and response.status <= 399) {
            self.route_group[@backingInt(r)] = route_no_bucket;
        }
    }

    /// The group's number, adding the name when it is new; null when it can't be kept.
    fn intern(self: *Limits, name: []const u8) ?u8 {
        assert(self.groups_len <= groups_max);
        if (name.len == 0 or name.len > group_name_max) {
            self.counts.header_bad += 1;
            return null;
        }
        for (name) |byte| {
            if (byte <= ' ' or byte > '~') {
                self.counts.header_bad += 1;
                return null;
            }
        }
        for (0..self.groups_len) |group| {
            const kept = self.group_names[group][0..self.group_lens[group]];
            if (std.mem.eql(u8, kept, name)) return @intCast(group);
        }
        if (self.groups_len == groups_max) {
            self.counts.groups_full += 1;
            return null;
        }
        const group: u8 = @intCast(self.groups_len);
        @memcpy(self.group_names[group][0..name.len], name);
        self.group_lens[group] = @intCast(name.len);
        self.groups_len += 1;
        assert(self.groups_len <= groups_max);
        return group;
    }

    fn errorLimit(self: *Limits, response: *const answer.Response, now: u64) void {
        const headers = &response.headers;
        assert(self.error_until <= now + wait_max_s * std.time.ns_per_s);
        assert(response.status >= 100);
        var stop = response.status == 420;
        if (headers.error_limit_remain) |text| {
            if (parseCount(text)) |remain| {
                stop = stop or remain <= error_limit_floor;
            } else self.counts.header_bad += 1;
        }
        if (!stop) return;
        self.error_until = @max(self.error_until, now + self.readWait(headers.error_limit_reset));
        self.counts.error_stops += 1;
    }

    fn update(self: *Limits, bucket: *Bucket, charge: Charge, response: *const answer.Response, now: u64) void {
        const headers = &response.headers;
        assert(bucket.limit == 0 or bucket.estimate <= bucket.limit);
        bucket.active_ns = now;
        bucket.last_used = now;
        bucket.estimate -|= cost(response.status);
        // After a 429, only the request sent once its wait ended may say what is left: an
        // older one's answer may predate the 429.
        const reopened = bucket.reopening and charge.reopened and charge.bucket != none;
        const fresh = bucket.limit == 0 or reopened;
        // Its answer settles the bucket: what it says is left, or, when it says nothing,
        // the estimate the 429 left, so the bucket waits a whole quiet window.
        if (reopened) bucket.reopening = false;
        if (self.readHeader(headers.ratelimit_limit, parseLimit)) |window| {
            bucket.limit = window.count;
            bucket.window_ns = window.window_ns;
        }
        const remaining = self.readHeader(headers.ratelimit_remaining, parseCount);
        const used = self.readHeader(headers.ratelimit_used, parseCount);
        if (bucket.limit > 0) {
            var left: u32 = @min(remaining orelse bucket.limit, bucket.limit);
            if (used) |count| left = @min(left, bucket.limit -| count);
            const known = remaining != null or used != null;
            if (!fresh) {
                bucket.estimate = @min(bucket.estimate, left);
            } else if (known) {
                bucket.estimate = left;
            } else {
                // A new, lower limit with nothing else read still bounds the estimate.
                bucket.estimate = @min(bucket.estimate, bucket.limit);
            }
        }
        if (response.status == 429) {
            bucket.closed_until = @max(bucket.closed_until, now + self.readWait(headers.retry_after));
            bucket.estimate = 0;
            bucket.reopening = true;
            self.counts.closed += 1;
        }
        assert(bucket.limit == 0 or bucket.estimate <= bucket.limit);
    }

    /// A wait header as `waitNs` reads it, counted when it is missing or not plain digits.
    fn readWait(self: *Limits, text: ?[]const u8) u64 {
        if (text) |value| {
            const plain = value.len > 0 and std.mem.findNone(u8, value, "0123456789") == null;
            if (!plain) self.counts.header_bad += 1;
        } else self.counts.header_missing += 1;
        const result = waitNs(text);
        assert(text != null or result == wait_default_s * std.time.ns_per_s);
        assert(result >= std.time.ns_per_s and result <= wait_max_s * std.time.ns_per_s);
        return result;
    }

    /// Reads one header of a bucketed answer, counting it when it is missing or bad.
    fn readHeader(self: *Limits, text: ?[]const u8, comptime parse: anytype) @typeInfo(@TypeOf(parse)).@"fn".return_type.? {
        const value = text orelse {
            self.counts.header_missing += 1;
            return null;
        };
        const parsed = parse(value);
        if (parsed == null) self.counts.header_bad += 1;
        assert(value.len > 0 or parsed == null);
        assert(self.counts.header_bad > 0 or parsed != null);
        return parsed;
    }

    fn waiting(self: *const Limits, r: route.Route, caller: u64, now: u64) bool {
        assert(self.waits_len <= waits_max);
        assert(self.probes_out <= route_count);
        for (self.waits[0..self.waits_len]) |wait| {
            if (wait.route == r and wait.caller == caller and now < wait.until) return true;
        }
        return false;
    }

    fn addWait(self: *Limits, r: route.Route, caller: u64, now: u64) void {
        assert(self.waits_len <= waits_max);
        assert(self.counts.route_waits >= self.waits_len);
        const until = now + route_wait_ns;
        self.counts.route_waits += 1;
        // The same route and caller, else the wait that ends soonest (an ended one first).
        var pick: u32 = 0;
        for (self.waits[0..self.waits_len], 0..) |wait, index| {
            if (wait.route == r and wait.caller == caller) {
                self.waits[index].until = @max(wait.until, until);
                return;
            }
            if (wait.until < self.waits[pick].until) pick = @intCast(index);
        }
        if (self.waits_len < waits_max) {
            pick = self.waits_len;
            self.waits_len += 1;
        } else if (self.waits[pick].until > now) {
            self.counts.waits_overwritten += 1;
        }
        self.waits[pick] = .{ .until = until, .caller = caller, .route = r };
    }

    fn find(self: *const Limits, group: u8, caller: u64) ?u16 {
        assert(self.buckets_len <= buckets_max);
        var position = hash(group, caller);
        var probes: u32 = 0;
        while (probes < index_size) : (probes += 1) {
            const slot = self.index[position];
            if (slot == none) return null;
            const bucket = &self.buckets[slot];
            if (bucket.group == group and bucket.caller == caller) return slot;
            position = (position + 1) & (index_size - 1);
        }
        // The index is never more than half full.
        unreachable;
    }

    /// The bucket for `group` and `caller`, made (by dropping another in a full table)
    /// when there is none.
    fn obtain(self: *Limits, group: u8, caller: u64, now: u64) u16 {
        assert(group < self.groups_len);
        if (self.find(group, caller)) |slot| return slot;
        var slot: u16 = undefined;
        if (self.buckets_len < buckets_max) {
            slot = @intCast(self.buckets_len);
            self.buckets_len += 1;
        } else {
            slot = self.evictee(now);
            self.unindex(slot);
            self.counts.evicted += 1;
        }
        self.buckets[slot] = .{ .group = group, .caller = caller, .last_used = now, .active_ns = now };
        self.indexAdd(slot);
        assert(self.find(group, caller) == slot);
        return slot;
    }

    /// The bucket used longest ago with nothing out, an open one before a closed one.
    fn evictee(self: *const Limits, now: u64) u16 {
        assert(self.buckets_len == buckets_max);
        var best: u16 = none;
        var best_closed = true;
        for (&self.buckets, 0..) |*bucket, slot| {
            if (bucket.out > 0) continue;
            const closed = now < bucket.closed_until;
            const better = best == none or (best_closed and !closed) or
                (closed == best_closed and bucket.last_used < self.buckets[best].last_used);
            if (better) {
                best = @intCast(slot);
                best_closed = closed;
            }
        }
        // At most `esi_requests_out_max` requests hold a bucket.
        assert(best != none);
        return best;
    }

    fn indexAdd(self: *Limits, slot: u16) void {
        const bucket = &self.buckets[slot];
        var position = hash(bucket.group, bucket.caller);
        var probes: u32 = 0;
        while (self.index[position] != none) : (probes += 1) {
            assert(probes < index_size);
            position = (position + 1) & (index_size - 1);
        }
        self.index[position] = slot;
        assert(slot < self.buckets_len);
    }

    /// Takes `slot` out of the index, shifting back the entries after it that would
    /// otherwise lose their way.
    fn unindex(self: *Limits, slot: u16) void {
        const mask = index_size - 1;
        const bucket = &self.buckets[slot];
        var hole = hash(bucket.group, bucket.caller);
        var probes: u32 = 0;
        while (self.index[hole] != slot) : (probes += 1) {
            assert(probes < index_size);
            assert(self.index[hole] != none);
            hole = (hole + 1) & mask;
        }
        var position = hole;
        var shifts: u32 = 0;
        while (shifts < index_size) : (shifts += 1) {
            position = (position + 1) & mask;
            const moving = self.index[position];
            if (moving == none) break;
            const home = hash(self.buckets[moving].group, self.buckets[moving].caller);
            // An entry whose home lies after the hole, up to where it sits, stays.
            if (((position -% home) & mask) < ((position -% hole) & mask)) continue;
            self.index[hole] = moving;
            hole = position;
        }
        self.index[hole] = none;
    }
};

const testing = std.testing;
const s_ns = std.time.ns_per_s;

fn headed(status: u16, headers: answer.Headers) answer.Response {
    return .{ .status = status, .body = "", .headers = headers };
}

const static = struct {
    var limits: Limits = undefined;
};

fn freshLimits() *Limits {
    static.limits.init();
    return &static.limits;
}

test "limits: counts and windows are read strictly" {
    try testing.expectEqual(@as(?u32, 0), parseCount("0"));
    try testing.expectEqual(@as(?u32, 999_999_999), parseCount("999999999"));
    for ([_][]const u8{ "", "1000000000", "1a", "+1", " 1", "-1" }) |text| {
        try testing.expectEqual(@as(?u32, null), parseCount(text));
    }
    const window = parseLimit("150/15m").?;
    try testing.expectEqual(@as(u32, 150), window.count);
    try testing.expectEqual(15 * 60 * s_ns, window.window_ns);
    try testing.expectEqual(24 * 3_600 * s_ns, parseLimit("1/24h").?.window_ns);
    for ([_][]const u8{ "", "150", "/15m", "0/15m", "150/0m", "150/15s", "150/15", "1/25h", "150/15M", "150/ 15m", "1/1441m", "150/m" }) |text| {
        try testing.expect(parseLimit(text) == null);
    }
}

test "limits: a wait is held to 1 second to an hour, 60 seconds when unreadable" {
    try testing.expectEqual(60 * s_ns, waitNs(null));
    try testing.expectEqual(1 * s_ns, waitNs("0"));
    try testing.expectEqual(7 * s_ns, waitNs("7"));
    try testing.expectEqual(3_600 * s_ns, waitNs("3601"));
    try testing.expectEqual(3_600 * s_ns, waitNs("99999999999999"));
    for ([_][]const u8{ "", "abc", "-5", "1.5", " 7", "Wed, 23 Dec 2026 08:15:00 GMT" }) |text| {
        try testing.expectEqual(60 * s_ns, waitNs(text));
    }
}

test "limits: answers cost by status" {
    try testing.expectEqual(@as(u32, 2), cost(200));
    try testing.expectEqual(@as(u32, 1), cost(304));
    try testing.expectEqual(@as(u32, 5), cost(404));
    try testing.expectEqual(@as(u32, 5), cost(420));
    try testing.expectEqual(@as(u32, 0), cost(429));
    try testing.expectEqual(@as(u32, 0), cost(503));
    try testing.expectEqual(@as(u32, 0), cost(101));
}

test "limits: retries back off in the background, once when live, never past the deadline" {
    const d: u64 = 60 * s_ns;
    try testing.expectEqual(Next{ .retry_counted = 1 * s_ns }, next(.background, 503, 0, 0, d));
    try testing.expectEqual(Next{ .retry_counted = 4 * s_ns }, next(.background, null, 1, 0, d));
    try testing.expectEqual(Next{ .retry_counted = 16 * s_ns }, next(.background, 502, 2, 0, d));
    // A 520 waits out its minute without spending a retry, or goes to the caller.
    try testing.expectEqual(Next{ .retry_after_wait = 60 * s_ns }, next(.background, 520, 3, 0, 2 * d));
    try testing.expectEqual(Next.deliver, next(.background, 520, 0, 0, d));
    try testing.expectEqual(Next.deliver, next(.background, 503, 3, 0, d));
    try testing.expectEqual(Next{ .retry_counted = 1 * s_ns }, next(.live, 502, 0, 0, d));
    try testing.expectEqual(Next.deliver, next(.live, 502, 1, 0, d));
    // A retry that would land on or past the deadline isn't made.
    try testing.expectEqual(Next.deliver, next(.background, 503, 2, d - 16 * s_ns, d));
    try testing.expectEqual(Next{ .retry_counted = d - 1 }, next(.background, 503, 0, d - 1 - s_ns, d));
    // 429 and 420 wait for their limit, however many retries were made, but not past the deadline.
    try testing.expectEqual(Next{ .retry_after_wait = 5 }, next(.live, 429, 1, 5, d));
    try testing.expectEqual(Next{ .retry_after_wait = 5 }, next(.background, 420, 3, 5, d));
    try testing.expectEqual(Next.deliver, next(.live, 429, 0, d, d));
    for ([_]u16{ 200, 304, 400, 401, 403, 404, 499, 600 }) |status| {
        try testing.expectEqual(Next.deliver, next(.background, status, 0, 0, d));
    }
}

test "limits: an unknown route sends one probe, and its answer names the group" {
    const l = freshLimits();
    try testing.expect(l.allowed(.skills, 7, .live, 0));
    const probe = l.onSend(.skills, 7, 0);
    try testing.expect(probe.probe);
    try testing.expect(!l.allowed(.skills, 7, .live, 0));
    try testing.expect(!l.allowed(.skills, 8, .live, 0));
    try testing.expect(l.allowed(.ship, 7, .live, 0));
    l.onAnswer(probe, .skills, 7, &headed(200, .{ .ratelimit_group = "char-detail", .ratelimit_limit = "20/1m", .ratelimit_remaining = "18" }), 1);
    l.checkInvariants();
    // 18 left: live may have three out (5 each), background must also leave 5 for live.
    var charges: [3]Charge = undefined;
    for (&charges) |*charge| {
        try testing.expect(l.allowed(.skills, 7, .live, 2));
        charge.* = l.onSend(.skills, 7, 2);
    }
    try testing.expect(!l.allowed(.skills, 7, .live, 2));
    for (charges) |charge| {
        l.onAnswer(charge, .skills, 7, &headed(200, .{ .ratelimit_group = "char-detail", .ratelimit_limit = "20/1m", .ratelimit_remaining = "18" }), 2);
    }
    try testing.expectEqual(@as(u32, 12), l.buckets[l.find(0, 7).?].estimate);
    try testing.expect(l.allowed(.skills, 7, .background, 3));
    _ = l.onSend(.skills, 7, 3);
    try testing.expect(!l.allowed(.skills, 7, .background, 3));
    try testing.expect(l.allowed(.skills, 7, .live, 3));
    // Another character's bucket for the same group is its own.
    try testing.expect(l.allowed(.skillqueue, 8, .background, 3));
    l.checkInvariants();
}

test "limits: a probe out holds back every bucket by one reserve" {
    const l = freshLimits();
    l.onAnswer(l.onSend(.skills, 7, 0), .skills, 7, &headed(200, .{ .ratelimit_group = "g", .ratelimit_limit = "40/1m", .ratelimit_remaining = "10" }), 0);
    _ = l.onSend(.skills, 7, 1);
    try testing.expect(l.allowed(.skills, 7, .live, 1));
    const probe = l.onSend(.ship, 7, 1);
    try testing.expect(!l.allowed(.skills, 7, .live, 1));
    l.onFailure(probe, .ship, 7, 1);
    // The lost probe may have been paid for by this bucket: 5 left, one out.
    try testing.expectEqual(@as(u32, 5), l.buckets[l.find(0, 7).?].estimate);
    try testing.expect(!l.allowed(.skills, 7, .live, 1));
}

test "limits: answers only lower the estimate, and a whole quiet window refills it" {
    const l = freshLimits();
    const group: answer.Headers = .{ .ratelimit_group = "g", .ratelimit_limit = "20/1m", .ratelimit_remaining = "12" };
    l.onAnswer(l.onSend(.skills, 7, 0), .skills, 7, &headed(200, group), 0);
    const slot = l.find(0, 7).?;
    try testing.expectEqual(@as(u32, 12), l.buckets[slot].estimate);
    var higher = group;
    higher.ratelimit_remaining = "19";
    l.onAnswer(l.onSend(.skills, 7, 1), .skills, 7, &headed(200, higher), 1);
    try testing.expectEqual(@as(u32, 10), l.buckets[slot].estimate);
    var used = group;
    used.ratelimit_remaining = "9";
    used.ratelimit_used = "15";
    l.onAnswer(l.onSend(.skills, 7, 2), .skills, 7, &headed(404, used), 2);
    try testing.expectEqual(@as(u32, 5), l.buckets[slot].estimate);
    try testing.expect(!l.allowed(.skills, 7, .background, 2));
    try testing.expect(l.allowed(.skills, 7, .live, 60 * s_ns + 1));
    try testing.expect(!l.allowed(.skills, 7, .background, 60 * s_ns + 1));
    try testing.expect(l.allowed(.skills, 7, .background, 60 * s_ns + 2));
    try testing.expectEqual(@as(u32, 20), l.buckets[slot].estimate);
}

test "limits: missing or bad headers change nothing but the count" {
    const l = freshLimits();
    l.onAnswer(l.onSend(.skills, 7, 0), .skills, 7, &headed(200, .{ .ratelimit_group = "g", .ratelimit_limit = "20/1m", .ratelimit_remaining = "20", .ratelimit_used = "0" }), 0);
    const slot = l.find(0, 7).?;
    try testing.expectEqual(@as(u32, 20), l.buckets[slot].estimate);
    l.onAnswer(l.onSend(.skills, 7, 1), .skills, 7, &headed(200, .{}), 1);
    try testing.expectEqual(@as(u64, 3), l.counts.header_missing);
    try testing.expectEqual(@as(u32, 18), l.buckets[slot].estimate);
    try testing.expectEqual(@as(u32, 20), l.buckets[slot].limit);
    // The route keeps its group, so its bucket still holds it back.
    try testing.expect(l.find(0, 7) != null and l.route_group[@backingInt(route.Route.skills)] == 0);
    l.onAnswer(l.onSend(.skills, 7, 2), .skills, 7, &headed(200, .{ .ratelimit_group = "g", .ratelimit_limit = "20/1s", .ratelimit_remaining = "x", .ratelimit_used = "-1" }), 2);
    try testing.expectEqual(@as(u64, 3), l.counts.header_bad);
    try testing.expectEqual(@as(u32, 16), l.buckets[slot].estimate);
    try testing.expectEqual(60 * s_ns, l.buckets[slot].window_ns);
}

test "limits: a route without a group on a 2xx has no bucket; a 5xx teaches nothing" {
    const l = freshLimits();
    l.onAnswer(l.onSend(.affiliation, 0, 0), .affiliation, 0, &headed(503, .{}), 0);
    try testing.expectEqual(route_unknown, l.route_group[@backingInt(route.Route.affiliation)]);
    l.onAnswer(l.onSend(.affiliation, 0, 0), .affiliation, 0, &headed(200, .{}), 0);
    try testing.expectEqual(route_unknown, l.route_group[@backingInt(route.Route.affiliation)]);
    l.onAnswer(l.onSend(.affiliation, 0, 0), .affiliation, 0, &headed(200, .{ .error_limit_remain = "100" }), 0);
    try testing.expectEqual(route_no_bucket, l.route_group[@backingInt(route.Route.affiliation)]);
    _ = l.onSend(.affiliation, 0, 0);
    try testing.expect(l.allowed(.affiliation, 0, .background, 0));
    try testing.expectEqual(@as(u32, 0), l.buckets_len);
}

test "limits: a 429 closes its bucket for Retry-After, then one goes at a time" {
    const l = freshLimits();
    const g: answer.Headers = .{ .ratelimit_group = "g", .ratelimit_limit = "20/15m", .ratelimit_remaining = "20" };
    l.onAnswer(l.onSend(.wallet, 7, 0), .wallet, 7, &headed(200, g), 0);
    var closed = g;
    closed.retry_after = "7";
    closed.ratelimit_remaining = "0";
    l.onAnswer(l.onSend(.wallet, 7, 0), .wallet, 7, &headed(429, closed), s_ns);
    try testing.expect(!l.allowed(.wallet, 7, .live, 8 * s_ns - 1));
    try testing.expect(l.allowed(.wallet, 7, .live, 8 * s_ns));
    const reopened = l.onSend(.wallet, 7, 8 * s_ns);
    try testing.expect(!l.allowed(.wallet, 7, .live, 8 * s_ns));
    l.onAnswer(reopened, .wallet, 7, &headed(200, g), 9 * s_ns);
    try testing.expectEqual(@as(u32, 20), l.buckets[l.find(0, 7).?].estimate);
    try testing.expect(l.allowed(.wallet, 7, .background, 9 * s_ns));
    // After another 429, an answer that says nothing leaves the bucket empty for a window.
    l.onAnswer(l.onSend(.wallet, 7, 9 * s_ns), .wallet, 7, &headed(429, closed), 9 * s_ns);
    l.onAnswer(l.onSend(.wallet, 7, 16 * s_ns), .wallet, 7, &headed(200, .{}), 16 * s_ns);
    try testing.expect(!l.buckets[l.find(0, 7).?].reopening);
    try testing.expect(!l.allowed(.wallet, 7, .live, 16 * s_ns + 15 * 60 * s_ns - 1));
    try testing.expect(l.allowed(.wallet, 7, .live, 16 * s_ns + 15 * 60 * s_ns));
    // On a route with no bucket, a 429 stops everything.
    l.assumeNoBucket(.affiliation);
    const later: u64 = 20 * 60 * s_ns;
    l.onAnswer(l.onSend(.affiliation, 0, later), .affiliation, 0, &headed(429, .{ .retry_after = "x" }), later);
    try testing.expect(!l.allowed(.wallet, 7, .live, later + 60 * s_ns - 1));
    try testing.expect(l.allowed(.wallet, 7, .live, later + 60 * s_ns));
    try testing.expectEqual(@as(u64, 3), l.counts.closed);
}

test "limits: the error limit floor and a 420 stop every request until the reset" {
    const l = freshLimits();
    l.assumeNoBucket(.affiliation);
    l.onAnswer(l.onSend(.affiliation, 0, 0), .affiliation, 0, &headed(200, .{ .error_limit_remain = "11", .error_limit_reset = "30" }), 0);
    try testing.expect(l.allowed(.affiliation, 0, .live, 0));
    l.onAnswer(l.onSend(.affiliation, 0, 0), .affiliation, 0, &headed(404, .{ .error_limit_remain = "10", .error_limit_reset = "30" }), 0);
    try testing.expect(!l.allowed(.affiliation, 0, .live, 30 * s_ns - 1));
    try testing.expect(!l.allowed(.skills, 7, .live, 30 * s_ns - 1));
    try testing.expect(l.allowed(.affiliation, 0, .live, 30 * s_ns));
    l.onAnswer(l.onSend(.affiliation, 0, 30 * s_ns), .affiliation, 0, &headed(420, .{ .error_limit_remain = "?" }), 30 * s_ns);
    try testing.expect(!l.allowed(.skills, 7, .live, 90 * s_ns - 1));
    try testing.expect(l.allowed(.skills, 7, .live, 90 * s_ns));
    try testing.expectEqual(@as(u64, 2), l.counts.error_stops);
    try testing.expectEqual(@as(u64, 1), l.counts.header_bad);
}

test "limits: a 520 holds that route for that character for 60 seconds" {
    const l = freshLimits();
    l.assumeNoBucket(.location);
    l.onAnswer(l.onSend(.location, 7, 0), .location, 7, &headed(520, .{}), s_ns);
    try testing.expect(!l.allowed(.location, 7, .live, 61 * s_ns - 1));
    try testing.expect(l.allowed(.location, 8, .live, s_ns));
    try testing.expect(l.allowed(.ship, 7, .live, s_ns));
    try testing.expect(l.allowed(.location, 7, .live, 61 * s_ns));
    // A full table gives way to the wait that ends soonest; the same pair is extended.
    // The ended wait gives way uncounted, then the one that ends soonest, counted.
    for (0..waits_max + 1) |caller| l.addWait(.ship, 100 + caller, 100 * s_ns + caller);
    try testing.expectEqual(@as(u64, 1), l.counts.waits_overwritten);
    try testing.expect(l.allowed(.ship, 100, .live, 100 * s_ns));
    try testing.expect(!l.allowed(.ship, 101, .live, 100 * s_ns));
    l.addWait(.ship, 100 + waits_max, 200 * s_ns);
    try testing.expectEqual(@as(u32, waits_max), l.waits_len);
    try testing.expect(!l.allowed(.ship, 100 + waits_max, .live, 260 * s_ns - 1));
    try testing.expect(l.allowed(.ship, 100 + waits_max, .live, 260 * s_ns));
}

test "limits: a full bucket table drops the one used longest ago with nothing out" {
    const l = freshLimits();
    const g: answer.Headers = .{ .ratelimit_group = "g", .ratelimit_limit = "20/1m", .ratelimit_remaining = "20" };
    l.onAnswer(l.onSend(.skills, 1, 0), .skills, 1, &headed(200, g), 0);
    const held = l.onSend(.skills, 1, 0);
    var caller: u64 = 2;
    while (caller < buckets_max + 41) : (caller += 1) {
        l.onAnswer(l.onSend(.skills, caller, caller), .skills, caller, &headed(200, g), caller);
    }
    l.checkInvariants();
    try testing.expectEqual(@as(u32, buckets_max), l.buckets_len);
    try testing.expectEqual(@as(u64, 40), l.counts.evicted);
    try testing.expect(l.find(0, 1) != null);
    try testing.expect(l.find(0, 2) == null);
    try testing.expect(l.find(0, 41) == null);
    try testing.expect(l.find(0, 42) != null);
    l.onFailure(held, .skills, 1, buckets_max + 41);
    try testing.expectEqual(@as(u32, 0), l.bucketOut());
}

test "limits: a full group table refuses new names, and bad names are counted" {
    const l = freshLimits();
    var name: [8]u8 = undefined;
    for (0..groups_max) |group| {
        const text = std.fmt.bufPrint(&name, "g{d}", .{group}) catch unreachable;
        try testing.expectEqual(@as(?u8, @intCast(group)), l.intern(text));
    }
    try testing.expectEqual(@as(?u8, null), l.intern("another"));
    try testing.expectEqual(@as(?u8, 3), l.intern("g3"));
    try testing.expectEqual(@as(u64, 1), l.counts.groups_full);
    try testing.expectEqual(@as(?u8, null), l.intern("has space"));
    try testing.expectEqual(@as(?u8, null), l.intern(""));
    const long: [group_name_max + 1]u8 = @splat('x');
    try testing.expectEqual(@as(?u8, null), l.intern(&long));
    try testing.expectEqual(@as(u64, 3), l.counts.header_bad);
    // A probe whose group can't be kept leaves the route unknown.
    l.onAnswer(l.onSend(.ship, 7, 0), .ship, 7, &headed(200, .{ .ratelimit_group = "another" }), 0);
    try testing.expectEqual(route_unknown, l.route_group[@backingInt(route.Route.ship)]);
}

test "limits: an answer from before a 429 can't reopen the bucket" {
    const l = freshLimits();
    const g: answer.Headers = .{ .ratelimit_group = "g", .ratelimit_limit = "20/15m", .ratelimit_remaining = "20" };
    l.onAnswer(l.onSend(.wallet, 7, 0), .wallet, 7, &headed(200, g), 0);
    const early = l.onSend(.wallet, 7, 0);
    const closing = l.onSend(.wallet, 7, 0);
    l.onAnswer(closing, .wallet, 7, &headed(429, .{ .retry_after = "1" }), 0);
    var late = g;
    late.ratelimit_remaining = "10";
    l.onAnswer(early, .wallet, 7, &headed(200, late), 1);
    const bucket = &l.buckets[l.find(0, 7).?];
    try testing.expect(bucket.reopening);
    try testing.expectEqual(@as(u32, 0), bucket.estimate);
    // Once open, one request at a time, and none while a probe is out anywhere.
    const probe = l.onSend(.ship, 7, 2 * s_ns);
    try testing.expect(!l.allowed(.wallet, 7, .live, 2 * s_ns));
    l.onFailure(probe, .ship, 7, 2 * s_ns);
    try testing.expect(l.allowed(.wallet, 7, .live, 2 * s_ns));
}

test "limits: a lost answer still takes the most an answer costs" {
    const l = freshLimits();
    l.onAnswer(l.onSend(.skills, 7, 0), .skills, 7, &headed(200, .{ .ratelimit_group = "g", .ratelimit_limit = "20/1m", .ratelimit_remaining = "20" }), 0);
    const lost = l.onSend(.skills, 7, 0);
    l.onFailure(lost, .skills, 7, 30 * s_ns);
    const bucket = &l.buckets[l.find(0, 7).?];
    try testing.expectEqual(@as(u32, 15), bucket.estimate);
    try testing.expectEqual(30 * s_ns, bucket.active_ns);
    // The window counts from when the answer should have come.
    _ = l.allowed(.skills, 7, .live, 90 * s_ns - 1);
    try testing.expectEqual(@as(u32, 15), bucket.estimate);
    _ = l.allowed(.skills, 7, .live, 90 * s_ns);
    try testing.expectEqual(@as(u32, 20), bucket.estimate);
}

test "limits: leading zeros don't make a wait long, and waits read are counted" {
    try testing.expectEqual(5 * s_ns, waitNs("0000000005"));
    try testing.expectEqual(1 * s_ns, waitNs("0000000000000"));
    try testing.expectEqual(3_600 * s_ns, waitNs("01000000000"));
    const l = freshLimits();
    l.assumeNoBucket(.affiliation);
    l.onAnswer(l.onSend(.affiliation, 0, 0), .affiliation, 0, &headed(420, .{}), 0);
    l.onAnswer(l.onSend(.affiliation, 0, 60 * s_ns), .affiliation, 0, &headed(420, .{ .error_limit_reset = "soon" }), 60 * s_ns);
    try testing.expectEqual(@as(u64, 1), l.counts.header_missing);
    try testing.expectEqual(@as(u64, 1), l.counts.header_bad);
}

test "limits: a wait for the same route and caller is extended, not doubled" {
    const l = freshLimits();
    l.addWait(.ship, 1, 0);
    l.addWait(.ship, 1, 10 * s_ns);
    try testing.expectEqual(@as(u32, 1), l.waits_len);
    try testing.expectEqual(70 * s_ns, l.waits[0].until);
}

test "limits: eviction passes over a closed bucket while an open one can go" {
    const l = freshLimits();
    const g: answer.Headers = .{ .ratelimit_group = "g", .ratelimit_limit = "20/1m", .ratelimit_remaining = "20" };
    l.onAnswer(l.onSend(.skills, 1, 0), .skills, 1, &headed(200, g), 0);
    l.onAnswer(l.onSend(.skills, 1, 0), .skills, 1, &headed(429, .{ .retry_after = "3600" }), 0);
    var caller: u64 = 2;
    while (caller <= buckets_max + 1) : (caller += 1) {
        l.onAnswer(l.onSend(.skills, caller, caller), .skills, caller, &headed(200, g), caller);
    }
    try testing.expectEqual(@as(u64, 1), l.counts.evicted);
    try testing.expect(l.find(0, 1) != null);
    try testing.expect(l.find(0, 2) == null);
    l.checkInvariants();
}

test "limits: a probe that doesn't say where it was charged costs every bucket of its caller" {
    const l = freshLimits();
    const g: answer.Headers = .{ .ratelimit_group = "g", .ratelimit_limit = "20/1m", .ratelimit_remaining = "20" };
    l.onAnswer(l.onSend(.skills, 7, 0), .skills, 7, &headed(200, g), 0);
    l.onAnswer(l.onSend(.skills, 8, 0), .skills, 8, &headed(200, g), 0);
    l.onFailure(l.onSend(.ship, 7, 1), .ship, 7, 1);
    try testing.expectEqual(@as(u32, 15), l.buckets[l.find(0, 7).?].estimate);
    try testing.expectEqual(@as(u32, 20), l.buckets[l.find(0, 8).?].estimate);
    l.onAnswer(l.onSend(.ship, 7, 2), .ship, 7, &headed(404, .{}), 2);
    try testing.expectEqual(@as(u32, 10), l.buckets[l.find(0, 7).?].estimate);
    try testing.expectEqual(2, l.buckets[l.find(0, 7).?].active_ns);
}

test "limits: a probe waits until each of its caller's buckets has room for it" {
    const l = freshLimits();
    const low: answer.Headers = .{ .ratelimit_group = "g", .ratelimit_limit = "30/1m", .ratelimit_remaining = "4" };
    l.onAnswer(l.onSend(.skills, 7, 0), .skills, 7, &headed(200, low), 0);
    // The unknown route may draw on that bucket, so it waits; another character's may go.
    try testing.expect(!l.allowed(.ship, 7, .live, 1));
    try testing.expect(l.allowed(.ship, 8, .live, 1));
    try testing.expect(!l.allowed(.ship, 7, .live, 60 * s_ns - 1));
    try testing.expect(l.allowed(.ship, 7, .live, 60 * s_ns));
    // A 429 empties the bucket: the probe waits for a whole quiet window after it, even
    // when nothing ever asks the closed bucket's own route again.
    l.onAnswer(l.onSend(.skills, 7, 60 * s_ns), .skills, 7, &headed(429, .{ .retry_after = "3600" }), 60 * s_ns);
    try testing.expect(!l.allowed(.ship, 7, .live, 61 * s_ns));
    try testing.expect(l.allowed(.ship, 7, .live, 120 * s_ns));
    try testing.expect(!l.allowed(.skills, 7, .live, 120 * s_ns));
    // A limit too small for one reserve doesn't hold probes back.
    const tiny: answer.Headers = .{ .ratelimit_group = "tiny", .ratelimit_limit = "3/1m", .ratelimit_remaining = "0" };
    l.onAnswer(l.onSend(.location, 9, 0), .location, 9, &headed(200, tiny), 0);
    try testing.expect(l.allowed(.ship, 9, .live, 1));
    l.checkInvariants();
}
