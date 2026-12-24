//! The speed test's arithmetic, with no I/O: the latency buckets, the fixed clock requests
//! are due on, the memory-growth rule, and the baseline file (tools/speed_baseline.zon) with
//! the rule that fails a run three times worse than it. tools/speed.zig does the I/O.

const std = @import("std");
const assert = std.debug.assert;

// ---- Latency buckets ----------------------------------------------------------------------

/// Sub-buckets per power of two: 16, so a bucket is at most 1/16 (6.25%) of its values wide.
const sub_bits: u6 = 4;
const sub_count: u32 = 1 << sub_bits;
/// The largest latency kept, in microseconds: 2^40 - 1, about twelve days. Reason: no run
/// lasts that long, so a larger value is a clock fault, and it is clamped, not lost.
pub const latency_us_max: u64 = (1 << 40) - 1;
/// Buckets: 16 exact ones for 0 to 15 us, then 16 for each power of two from 2^4 to 2^39.
pub const bucket_count: u32 = sub_count + (40 - sub_bits) * sub_count;

comptime {
    assert(bucket_count == 592);
}

/// A latency histogram: counts per bucket, the total and the exact slowest.
pub const Latencies = struct {
    counts: [bucket_count]u64 = @splat(0),
    total: u64 = 0,
    slowest_us: u64 = 0,

    pub fn record(self: *Latencies, us: u64) void {
        const kept = @min(us, latency_us_max);
        const index = bucketOf(kept);
        assert(index < bucket_count);
        self.counts[index] += 1;
        self.total += 1;
        self.slowest_us = @max(self.slowest_us, kept);
        assert(self.counts[index] <= self.total);
    }

    /// The latency at or below which `per_mille` thousandths of the values fall, as its
    /// bucket's upper bound (never above the slowest seen); 0 with no values.
    pub fn percentile(self: *const Latencies, per_mille: u32) u64 {
        assert(per_mille > 0 and per_mille <= 1000);
        if (self.total == 0) return 0;
        // The rank of the value wanted, 1-based, rounded up.
        const rank = (self.total * per_mille + 999) / 1000;
        assert(rank >= 1 and rank <= self.total);
        var seen: u64 = 0;
        for (self.counts, 0..) |count, index| {
            seen += count;
            if (seen >= rank) return @min(upperOf(@intCast(index)), self.slowest_us);
        }
        unreachable; // The counts add up to `total`, and rank is at most that.
    }
};

/// The bucket a latency falls in.
pub fn bucketOf(us: u64) u32 {
    assert(us <= latency_us_max);
    if (us < sub_count) return @intCast(us);
    const exponent: u6 = @intCast(63 - @clz(us));
    assert(exponent >= sub_bits and exponent < 40);
    const sub: u64 = (us >> (exponent - sub_bits)) & (sub_count - 1);
    const index = (@as(u64, exponent) - sub_bits + 1) * sub_count + sub;
    assert(index < bucket_count);
    return @intCast(index);
}

/// The largest latency a bucket holds.
pub fn upperOf(index: u32) u64 {
    assert(index < bucket_count);
    if (index < sub_count) return index;
    const exponent: u6 = @intCast(index / sub_count + sub_bits - 1);
    const sub: u64 = index % sub_count;
    const width: u64 = @as(u64, 1) << (exponent - sub_bits);
    const lower = (sub_count + sub) << (exponent - sub_bits);
    assert(bucketOf(lower) == index);
    return lower + width - 1;
}

// ---- The fixed clock ----------------------------------------------------------------------

/// Requests due at a fixed rate from `start_ns`: request i is due at start + i * period. A
/// latency is counted from when its request was due, not from when it went out, so a stall
/// in the server (or in the load program) shows in the numbers instead of hiding.
pub const Schedule = struct {
    start_ns: u64,
    period_ns: u64,

    /// A schedule of `per_second` requests a second from `start_ns`.
    pub fn init(start_ns: u64, per_second: u32) Schedule {
        assert(per_second > 0 and per_second <= std.time.ns_per_s);
        const schedule: Schedule = .{ .start_ns = start_ns, .period_ns = std.time.ns_per_s / per_second };
        assert(schedule.period_ns >= 1);
        return schedule;
    }

    pub fn dueAt(self: Schedule, index: u64) u64 {
        assert(self.period_ns > 0);
        const due = self.start_ns + index * self.period_ns;
        assert(due >= self.start_ns);
        return due;
    }

    /// How many requests are due by `now_ns`: those with dueAt(i) <= now.
    pub fn dueBy(self: Schedule, now_ns: u64) u64 {
        assert(self.period_ns > 0);
        if (now_ns < self.start_ns) return 0;
        const due = (now_ns - self.start_ns) / self.period_ns + 1;
        assert(self.dueAt(due - 1) <= now_ns);
        return due;
    }
};

/// Microseconds from a request's due time to its answer; 0 when the answer came first,
/// which only a clock fault could cause.
pub fn latencyUs(due_ns: u64, done_ns: u64) u64 {
    assert(due_ns > 0);
    const us = if (done_ns > due_ns) (done_ns - due_ns) / std.time.ns_per_us else 0;
    assert(us <= done_ns / std.time.ns_per_us);
    return us;
}

/// Requests a second, from `count` answers in `elapsed_ns`.
pub fn perSecond(count: u64, elapsed_ns: u64) u32 {
    assert(elapsed_ns > 0);
    const rate = count * std.time.ns_per_s / elapsed_ns;
    assert(rate <= count * std.time.ns_per_s);
    return @intCast(@min(rate, std.math.maxInt(u32)));
}

// ---- Memory -------------------------------------------------------------------------------

/// Whether memory grew by more than 2% from the middle of a run to its end: `middle_kib` and
/// `end_kib` are the server's resident memory at those times.
pub fn memoryGrew(middle_kib: u64, end_kib: u64) bool {
    assert(middle_kib > 0);
    assert(middle_kib < (1 << 50) and end_kib < (1 << 50));
    return end_kib * 100 > middle_kib * 102;
}

// ---- The baseline -------------------------------------------------------------------------

/// The most pages a baseline names. Reason: the test loads six pages; room for more.
pub const pages_max: u32 = 16;
/// A run fails when it is this many times worse than the baseline. Reason: a shared runner's
/// timing is noisy, and three times worse is a real slowdown, not noise.
pub const worse_factor: u64 = 3;

/// One page's numbers: the flat-out rate, and the fixed-rate run's p50 and p99.
pub const PageNumbers = struct {
    name: []const u8,
    requests_per_second: u32,
    p50_us: u64,
    p99_us: u64,
};

pub const Baseline = struct {
    pages: []const PageNumbers,
};

pub const BaselineError = error{ BaselineSyntax, BaselineTooLarge, BaselineInvalid };

/// The scratch a baseline is parsed in. Reason: sixteen pages of short names and four
/// numbers take a few KiB; this leaves room.
pub const baseline_scratch_size: u32 = 64 * 1024;

/// Parses tools/speed_baseline.zon into `scratch`, which the result points into.
pub fn parseBaseline(source: [:0]const u8, scratch: []u8) BaselineError!Baseline {
    assert(scratch.len >= baseline_scratch_size);
    assert(source.len < scratch.len);
    var fixed: std.heap.FixedBufferAllocator = .init(scratch);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const baseline = std.zon.parse.fromSlice(Baseline, .{
        .gpa = fixed.allocator(),
        .arena = fixed.allocator(),
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.BaselineTooLarge,
        error.ParseZon => return error.BaselineSyntax,
    };
    if (baseline.pages.len == 0 or baseline.pages.len > pages_max) return error.BaselineInvalid;
    for (baseline.pages, 0..) |page, index| {
        if (page.name.len == 0 or page.requests_per_second == 0 or page.p50_us > page.p99_us) {
            return error.BaselineInvalid;
        }
        for (baseline.pages[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, page.name)) return error.BaselineInvalid;
        }
    }
    assert(baseline.pages.len > 0);
    return baseline;
}

/// The page named `name` in the baseline, or null.
pub fn find(baseline: Baseline, name: []const u8) ?PageNumbers {
    assert(name.len > 0);
    assert(baseline.pages.len <= pages_max);
    for (baseline.pages) |page| {
        if (std.mem.eql(u8, page.name, name)) return page;
    }
    return null;
}

/// What a page's numbers are three times worse than the baseline in, if any.
pub const Worse = enum { none, rate, p50, p99 };

/// Compares a run's numbers with the baseline's: the rate a third of the baseline's or less,
/// or a percentile three times or more (with a floor of 1 ms, below which timing is noise).
pub fn compare(base: PageNumbers, run: PageNumbers) Worse {
    assert(base.requests_per_second > 0);
    assert(std.mem.eql(u8, base.name, run.name));
    if (@as(u64, run.requests_per_second) * worse_factor <= base.requests_per_second) return .rate;
    const floor_us: u64 = 1000;
    if (run.p50_us >= worse_factor * @max(base.p50_us, floor_us)) return .p50;
    if (run.p99_us >= worse_factor * @max(base.p99_us, floor_us)) return .p99;
    return .none;
}

// ---- Tests --------------------------------------------------------------------------------

const testing = std.testing;

test "every value falls in a bucket whose bounds hold it, and buckets are in order" {
    var us: u64 = 0;
    var steps: u32 = 0;
    var last_index: u32 = 0;
    while (us <= latency_us_max and steps < 100_000) : (steps += 1) {
        const index = bucketOf(us);
        try testing.expect(index >= last_index);
        try testing.expect(upperOf(index) >= us);
        if (index > 0) try testing.expect(upperOf(index - 1) < us);
        // A bucket is at most 1/16 of its values wide.
        try testing.expect(upperOf(index) - us <= us / 16 + 1);
        last_index = index;
        us += 1 + us / 37;
    }
    try testing.expect(us > latency_us_max);
    try testing.expectEqual(bucket_count - 1, bucketOf(latency_us_max));
    try testing.expectEqual(latency_us_max, upperOf(bucket_count - 1));
    try testing.expectEqual(@as(u32, 15), bucketOf(15));
    try testing.expectEqual(@as(u32, 16), bucketOf(16));
    try testing.expectEqual(@as(u32, 31), bucketOf(31));
    try testing.expectEqual(@as(u32, 32), bucketOf(32));
    try testing.expectEqual(@as(u64, 33), upperOf(32));
}

test "percentiles come from the counts, capped at the slowest" {
    var latencies: Latencies = .{};
    try testing.expectEqual(@as(u64, 0), latencies.percentile(500));
    var value: u64 = 1;
    while (value <= 100) : (value += 1) latencies.record(value);
    try testing.expectEqual(@as(u64, 100), latencies.total);
    // The 50th value is 50, in the bucket 48 to 51.
    try testing.expectEqual(@as(u64, 51), latencies.percentile(500));
    try testing.expectEqual(@as(u64, 99), latencies.percentile(990));
    try testing.expectEqual(@as(u64, 100), latencies.percentile(1000));
    try testing.expectEqual(@as(u64, 1), latencies.percentile(1));
    latencies.record(latency_us_max + 5);
    try testing.expectEqual(latency_us_max, latencies.slowest_us);
    try testing.expectEqual(latency_us_max, latencies.percentile(1000));
}

test "one slow request in a hundred shows in p99 and not p50" {
    var latencies: Latencies = .{};
    var index: u32 = 0;
    while (index < 99) : (index += 1) latencies.record(200);
    latencies.record(90_000);
    try testing.expect(latencies.percentile(500) <= 207);
    try testing.expect(latencies.percentile(990) <= 207);
    try testing.expectEqual(@as(u64, 90_000), latencies.percentile(1000));
    latencies.record(90_000);
    try testing.expect(latencies.percentile(990) >= 90_000);
}

test "the fixed clock: requests are due on time, and latency counts from then" {
    const schedule: Schedule = .init(1_000_000_000, 1000);
    try testing.expectEqual(@as(u64, 1_000_000), schedule.period_ns);
    try testing.expectEqual(@as(u64, 1_000_000_000), schedule.dueAt(0));
    try testing.expectEqual(@as(u64, 1_005_000_000), schedule.dueAt(5));
    try testing.expectEqual(@as(u64, 0), schedule.dueBy(999_999_999));
    try testing.expectEqual(@as(u64, 1), schedule.dueBy(1_000_000_000));
    try testing.expectEqual(@as(u64, 1), schedule.dueBy(1_000_999_999));
    try testing.expectEqual(@as(u64, 2), schedule.dueBy(1_001_000_000));
    // A request due at 5 ms that went out late, at 9 ms, and was answered at 10 ms took
    // 5 ms, not 1.
    try testing.expectEqual(@as(u64, 5000), latencyUs(schedule.dueAt(5), 1_010_000_000));
    try testing.expectEqual(@as(u64, 0), latencyUs(schedule.dueAt(5), 1_004_000_000));
}

test "requests a second" {
    try testing.expectEqual(@as(u32, 500), perSecond(5000, 10 * std.time.ns_per_s));
    try testing.expectEqual(@as(u32, 0), perSecond(0, std.time.ns_per_s));
    try testing.expectEqual(@as(u32, 3), perSecond(10, 3 * std.time.ns_per_s));
}

test "memory growing by more than 2% fails, 2% does not" {
    try testing.expect(!memoryGrew(100_000, 102_000));
    try testing.expect(memoryGrew(100_000, 102_001));
    try testing.expect(!memoryGrew(100_000, 90_000));
}

const good_baseline =
    \\.{ .pages = .{
    \\    .{ .name = "home", .requests_per_second = 3000, .p50_us = 200, .p99_us = 900 },
    \\    .{ .name = "account", .requests_per_second = 1000, .p50_us = 2000, .p99_us = 6000 },
    \\} }
;

test "the baseline parses, and each page is found by name" {
    var scratch: [baseline_scratch_size]u8 = undefined;
    const baseline = try parseBaseline(good_baseline, &scratch);
    try testing.expectEqual(@as(usize, 2), baseline.pages.len);
    const account = find(baseline, "account").?;
    try testing.expectEqual(@as(u32, 1000), account.requests_per_second);
    try testing.expectEqual(@as(u64, 6000), account.p99_us);
    try testing.expect(find(baseline, "people") == null);
}

test "a bad baseline is a named error" {
    var scratch: [baseline_scratch_size]u8 = undefined;
    try testing.expectError(error.BaselineSyntax, parseBaseline(".{ .pages = ", &scratch));
    try testing.expectError(error.BaselineSyntax, parseBaseline(".{ .pages = .{}, .other = 1 }", &scratch));
    try testing.expectError(error.BaselineInvalid, parseBaseline(".{ .pages = .{} }", &scratch));
    try testing.expectError(error.BaselineInvalid, parseBaseline(
        \\.{ .pages = .{ .{ .name = "a", .requests_per_second = 0, .p50_us = 1, .p99_us = 2 } } }
    , &scratch));
    try testing.expectError(error.BaselineInvalid, parseBaseline(
        \\.{ .pages = .{ .{ .name = "a", .requests_per_second = 1, .p50_us = 3, .p99_us = 2 } } }
    , &scratch));
    try testing.expectError(error.BaselineInvalid, parseBaseline(
        \\.{ .pages = .{
        \\    .{ .name = "a", .requests_per_second = 1, .p50_us = 1, .p99_us = 2 },
        \\    .{ .name = "a", .requests_per_second = 1, .p50_us = 1, .p99_us = 2 },
        \\} }
    , &scratch));
}

test "a run fails only when three times worse than the baseline" {
    const base: PageNumbers = .{ .name = "home", .requests_per_second = 3000, .p50_us = 2000, .p99_us = 9000 };
    var run = base;
    try testing.expectEqual(Worse.none, compare(base, run));
    run.requests_per_second = 1001;
    try testing.expectEqual(Worse.none, compare(base, run));
    run.requests_per_second = 1000;
    try testing.expectEqual(Worse.rate, compare(base, run));
    run = base;
    run.p50_us = 5999;
    try testing.expectEqual(Worse.none, compare(base, run));
    run.p50_us = 6000;
    try testing.expectEqual(Worse.p50, compare(base, run));
    run = base;
    run.p99_us = 27_000;
    try testing.expectEqual(Worse.p99, compare(base, run));
    // Under a millisecond, timing is noise: 100 us against 20 us passes.
    const quick: PageNumbers = .{ .name = "home", .requests_per_second = 3000, .p50_us = 20, .p99_us = 30 };
    run = quick;
    run.p50_us = 100;
    run.p99_us = 2999;
    try testing.expectEqual(Worse.none, compare(quick, run));
    // Both worse: the rate is named first.
    run.requests_per_second = 10;
    run.p99_us = 1_000_000;
    try testing.expectEqual(Worse.rate, compare(quick, run));
}
