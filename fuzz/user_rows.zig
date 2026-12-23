//! Fuzz target for a person's page's read (`cc.admin.user_reads.UserJob.takeRow`): rows
//! as the backend hands them over, which the app treats as untrusted.
//!
//! Each iteration feeds one job a run of rows drawn near what Postgres would send: parts
//! in order or out of it (and past the three), numbers that are next or skip, each column
//! NULL or set (names good or refused, labels, a leave whose times agree or don't), and
//! flags. A row the job takes must leave it consistent: the person's own row came first
//! and once, the parts never went back, each part's numbers ran 1, 2, 3, a main is only the
//! first character, and every kept name and group is one the app would show. A row it
//! refuses ends the run of rows, as a failed job does.
//!
//! The run fails with `error.LimitMissed` unless every part was taken and each named
//! refusal of the job came up. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const user_reads = cc.admin.user_reads;
const query = cc.pg.query;

pub const Error = error{ Mismatch, LimitMissed };

/// Rows fed to one job at most.
const rows_per_job_max: u32 = 12;
const refusals = [_]anyerror{ error.PartInvalid, error.NumberInvalid, error.ColumnsInvalid, error.MainUnexpected, error.LeaveInvalid, error.NameInvalid, error.LeaderFlagInvalid };

const Counts = struct {
    iterations: u32 = 0,
    taken: [3]u32 = @splat(0),
    refused: [refusals.len]u32 = @splat(0),
};

/// One row's fields in the backend's binary format, behind its column count.
const Row = struct {
    bytes: [256]u8 = undefined,
    len: u32 = 2,

    fn int8(self: *Row, value: i64) void {
        assert(self.len + 12 <= self.bytes.len);
        std.mem.writeInt(i32, self.bytes[self.len..][0..4], 8, .big);
        std.mem.writeInt(i64, self.bytes[self.len + 4 ..][0..8], value, .big);
        self.len += 12;
    }

    fn text(self: *Row, value: ?[]const u8) void {
        const bytes = value orelse return self.int8OrNull(null);
        assert(self.len + 4 + bytes.len <= self.bytes.len);
        std.mem.writeInt(i32, self.bytes[self.len..][0..4], @intCast(bytes.len), .big);
        @memcpy(self.bytes[self.len + 4 ..][0..bytes.len], bytes);
        self.len += 4 + @as(u32, @intCast(bytes.len));
    }

    fn int8OrNull(self: *Row, value: ?i64) void {
        if (value) |set| return self.int8(set);
        assert(self.len + 4 <= self.bytes.len);
        std.mem.writeInt(i32, self.bytes[self.len..][0..4], -1, .big);
        self.len += 4;
    }

    fn flag(self: *Row, value: ?bool) void {
        const set = value orelse return self.int8OrNull(null);
        assert(self.len + 5 <= self.bytes.len);
        std.mem.writeInt(i32, self.bytes[self.len..][0..4], 1, .big);
        self.bytes[self.len + 4] = @intFromBool(set);
        self.len += 5;
    }

    fn fields(self: *Row) query.Row {
        assert(self.len > 2);
        std.mem.writeInt(u16, self.bytes[0..2], 9, .big);
        return .{ .reader = .{ .body = self.bytes[0..self.len], .position = 2 }, .columns = 9 };
    }
};

fn maybe(random: std.Random, value: anytype) ?@TypeOf(value) {
    return if (random.uintLessThan(u32, 8) == 0) null else value;
}

/// A row near the next one the job expects: part `part`, number `at`.
fn draw(random: std.Random, part: i64, at: i64) Row {
    assert(at > 0);
    var row: Row = .{};
    const names = [_][]const u8{ "Ann Bee", "Bob Cee", " Bad", "Caps", "" };
    const shift: i64 = if (random.uintLessThan(u32, 6) == 0) random.intRangeAtMost(i64, -1, 2) else 0;
    row.int8OrNull(maybe(random, part + shift));
    row.int8OrNull(maybe(random, at + @intFromBool(random.uintLessThan(u32, 8) == 0)));
    const person = part == 0;
    if (person and random.uintLessThan(u32, 4) != 0) {
        for (0..3) |_| row.int8OrNull(null);
    } else {
        row.int8OrNull(maybe(random, @as(i64, 90000000) + random.uintAtMost(u32, 9)));
        row.text(maybe(random, names[random.uintLessThan(usize, names.len)]));
        row.text(if (random.boolean()) null else "Label");
    }
    row.flag(maybe(random, random.uintLessThan(u32, 4) == 0));
    const start: i64 = 3600 * @as(i64, random.uintAtMost(u32, 4));
    const leave = person and random.boolean();
    row.int8OrNull(if (leave) maybe(random, start) else null);
    row.int8OrNull(if (leave) maybe(random, start + 3600 * @as(i64, random.uintAtMost(u32, 2))) else null);
    row.text(if (random.uintLessThan(u32, 8) == 0) "note" else null);
    return row;
}

/// What a job that took its rows must hold.
fn check(job: *const user_reads.UserJob) Error!void {
    if (!job.found or job.counts[0] != 1) return error.Mismatch;
    for (job.characters[0..job.counts[1]], 0..) |*character, at| {
        if (character.main and at > 0) return error.Mismatch;
        if (!cc.sso.jwt.nameValid(character.nameSlice())) return error.Mismatch;
    }
    for (job.groups[0..job.counts[2]]) |*group| if (group.group == 0 or group.name.len == 0) return error.Mismatch;
    if (job.leave) |away| if (away.start >= away.end) return error.Mismatch;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    var job: user_reads.UserJob = .init(5);
    var part: i64 = 0;
    var fed: u32 = 0;
    while (fed < rows_per_job_max) : (fed += 1) {
        if (fed > 0 and random.uintLessThan(u32, 3) == 0) part = @min(part + 1, 2);
        const at: i64 = @intCast(job.counts[@intCast(part)] + 1);
        var row = draw(random, part, at);
        var fields = row.fields();
        const before = job.last;
        job.takeRow(&fields) catch |err| {
            for (refusals, 0..) |known, index| counts.refused[index] += @intFromBool(err == known);
            return;
        };
        if (@backingInt(job.last) < @backingInt(before)) return error.Mismatch;
        counts.taken[@backingInt(job.last)] += 1;
        try check(&job);
    }
    assert(fed == rows_per_job_max);
    assert(job.found);
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x0a5e_70e5_0a5e_70e5);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz user_rows: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz user_rows: seed={d} taken={any} refused={any}\n", .{ seed, counts.taken, counts.refused });
    for (counts.taken) |taken| if (taken == 0) return error.LimitMissed;
    for (counts.refused) |refused| if (refused == 0) return error.LimitMissed;
}
