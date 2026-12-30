//! Fuzz target for the industry jobs reader (`cc.esi.industry_jobs`): GET
//! /characters/{character_id}/industry/jobs.
//!
//! Each iteration draws a list from a model: up to the limit of jobs of every status and
//! activity, with or without a product, with the members the reader skips (where the
//! blueprint is, the facility, who installed it, the cost, an unknown member) in any order,
//! and with space anywhere JSON allows. Written clean, the reader must give back exactly
//! the model. Then the list is broken one way: a named fault (a job past the limit, a
//! status ESI doesn't name, a required field missing, a job given twice, an ID out of
//! range, runs or an activity out of range, a bad date) must give its named error, and a
//! cut at any byte or one byte changed must give an error or a result inside every bound.
//!
//! The run fails with `error.LimitMissed` unless lists were read clean, one at the limit
//! among them, and each named fault came up. Every loop is bounded; a failing seed replays
//! exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const jobs = cc.esi.industry_jobs;
const Job = jobs.Job;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { too_many, status, field_missing, twice, id, number, date };
const fault_count = std.enums.values(Fault).len;

const body_size_max: u32 = (jobs.jobs_max + 1) * 640;

const Counts = struct {
    iterations: u32 = 0,
    clean: u32 = 0,
    full: u32 = 0,
    broken: u32 = 0,
    faults: [fault_count]u32 = @splat(0),
};

const State = struct {
    rows: [jobs.jobs_max + 1]Job = undefined,
    count: u32 = 0,
    out: [jobs.jobs_max]Job = undefined,
    body: [body_size_max]u8 = undefined,
};

const W = std.Io.Writer;

fn space(random: std.Random, w: *W) W.Error!void {
    assert(w.end <= w.buffer.len);
    const before = w.end;
    if (random.uintLessThan(u8, 8) == 0) try w.writeAll(if (random.boolean()) " " else "\n\t");
    assert(w.end >= before);
}

/// A date's text for Unix seconds `time`.
fn writeDate(w: *W, time: i64) W.Error!void {
    assert(time >= 0);
    const seconds: u64 = @intCast(time);
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    const start = w.end;
    try w.print("\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\"", .{
        day.year,                month.month.numeric(),      month.day_index + 1,
        clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute(),
    });
    assert(w.end - start == 22);
}

fn drawJob(random: std.Random, job: *Job, index: u32) void {
    assert(index <= jobs.jobs_max);
    const start = random.intRangeAtMost(i64, 1_600_000_000, 2_000_000_000);
    job.* = .{
        .job_id = random.intRangeAtMost(u32, 1, jobs.id_max - jobs.jobs_max - 1) / (jobs.jobs_max + 1) * (jobs.jobs_max + 1) + index + 1,
        .activity = if (random.boolean()) random.intRangeAtMost(u16, 0, 12) else random.intRangeAtMost(u16, 0, jobs.activity_max),
        .blueprint_type_id = random.intRangeAtMost(u32, 1, jobs.id_max),
        .product_type_id = if (random.boolean()) 0 else random.intRangeAtMost(u32, 1, jobs.id_max),
        .runs = if (random.boolean()) random.intRangeAtMost(u32, 1, 100) else random.intRangeAtMost(u32, 1, jobs.runs_max),
        .start = start,
        .end = start + random.intRangeAtMost(i64, 0, 30 * 86_400),
        .status = random.enumValue(jobs.Status),
    };
    assert(job.job_id >= 1 and job.job_id <= jobs.id_max);
}

/// One job's members, in an order drawn for it, the fault's change made to it.
fn writeJob(random: std.Random, w: *W, job: *const Job, fault: ?Fault) W.Error!void {
    assert(job.job_id >= 1);
    var order: [12]u8 = undefined;
    for (&order, 0..) |*slot, at| slot.* = @intCast(at);
    random.shuffle(u8, &order);
    // The required member a missing-field fault leaves out.
    const missing: u8 = if (fault == .field_missing) random.uintAtMost(u8, 6) else 255;
    // Which value an ID or number fault breaks: 0 the product (an ID past the bound) or the
    // activity, 1 the job's ID (0) or runs past the bound, 2 the blueprint (0) or no runs.
    const variant = random.uintLessThan(u8, 3);
    try w.writeByte('{');
    var first = true;
    for (order) |member| {
        if (member == missing) continue;
        if (member == 7 and job.product_type_id == 0) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try space(random, w);
        try writeMember(random, w, job, member, if (fault) |f| .{ .fault = f, .variant = variant } else null);
        try space(random, w);
    }
    try w.writeByte('}');
}

const Broken = struct { fault: Fault, variant: u8 };

fn writeMember(random: std.Random, w: *W, job: *const Job, member: u8, broken: ?Broken) W.Error!void {
    const fault: ?Fault = if (broken) |b| b.fault else null;
    const variant: u8 = if (broken) |b| b.variant else 255;
    assert(member < 12);
    const statuses = [_][]const u8{ "active", "cancelled", "delivered", "paused", "ready", "reverted" };
    switch (member) {
        0 => try w.print("\"job_id\":{d}", .{if (fault == .id and variant == 1) 0 else job.job_id}),
        1 => try w.print("\"activity_id\":{d}", .{if (fault == .number and variant == 0) jobs.activity_max + 1 else job.activity}),
        2 => try w.print("\"blueprint_type_id\":{d}", .{if (fault == .id and variant == 2) 0 else job.blueprint_type_id}),
        3 => try w.print("\"runs\":{d}", .{if (fault == .number and variant == 1) @as(u64, jobs.runs_max) + 1 else if (fault == .number and variant == 2) 0 else job.runs}),
        4 => {
            try w.writeAll("\"start_date\":");
            if (fault == .date) try w.writeAll("\"2026-12-30 10:00:00\"") else try writeDate(w, job.start);
        },
        5 => {
            try w.writeAll("\"end_date\":");
            try writeDate(w, job.end);
        },
        6 => try w.print("\"status\":\"{s}\"", .{if (fault == .status) "finished" else statuses[@backingInt(job.status)]}),
        7 => try w.print("\"product_type_id\":{d}", .{if (fault == .id and variant == 0) @as(u64, jobs.id_max) + 1 else job.product_type_id}),
        8 => try w.print("\"blueprint_id\":{d},\"blueprint_location_id\":60003760", .{random.int(u40)}),
        9 => try w.print("\"facility_id\":{d},\"installer_id\":{d},\"duration\":{d}", .{ random.int(u40), random.int(u31), random.int(u24) }),
        10 => try w.writeAll("\"cost\":118.01,\"probability\":1,\"licensed_runs\":200"),
        11 => try w.writeAll("\"unknown\":{\"a\":[1,2,{\"b\":null}]}"),
        else => unreachable,
    }
}

fn writeList(random: std.Random, state: *State, fault: ?Fault) W.Error![]const u8 {
    assert(state.count <= jobs.jobs_max + 1);
    var w: W = .fixed(&state.body);
    try w.writeByte('[');
    // The job a fault changes.
    const faulted = random.uintLessThan(u32, @max(state.count, 1));
    for (state.rows[0..state.count], 0..) |*job, at| {
        if (at > 0) try w.writeByte(',');
        try space(random, &w);
        try writeJob(random, &w, job, if (at == faulted) fault else null);
    }
    try w.writeByte(']');
    return w.buffered();
}

fn checkClean(state: *State, body: []const u8, counts: *Counts) Error!void {
    const count = jobs.parseJobs(body, &state.out) catch return error.Mismatch;
    if (count != state.count) return error.Mismatch;
    for (state.rows[0..count], state.out[0..count]) |want, have| {
        if (!std.meta.eql(want, have)) return error.Mismatch;
    }
    counts.clean += 1;
    if (count == jobs.jobs_max) counts.full += 1;
}

/// Whatever a broken list gives back is an error or jobs inside every bound.
fn checkBounded(state: *State, body: []const u8) Error!void {
    const count = jobs.parseJobs(body, &state.out) catch return;
    if (count > jobs.jobs_max) return error.Mismatch;
    for (state.out[0..count], 0..) |*job, at| {
        if (job.job_id == 0 or job.blueprint_type_id == 0 or job.runs == 0 or job.runs > jobs.runs_max) return error.Mismatch;
        if (job.activity > jobs.activity_max or job.product_type_id > jobs.id_max or job.start < 0 or job.end < 0) return error.Mismatch;
        for (state.out[0..at]) |*earlier| if (earlier.job_id == job.job_id) return error.Mismatch;
    }
}

fn expectFault(random: std.Random, state: *State, fault: Fault, counts: *Counts) Error!void {
    if (fault == .too_many) {
        for (state.count..jobs.jobs_max + 1) |at| drawJob(random, &state.rows[at], @intCast(at));
        state.count = jobs.jobs_max + 1;
    }
    if (state.count == 0) {
        drawJob(random, &state.rows[0], 0);
        state.count = 1;
    }
    if (fault == .twice) {
        state.rows[state.count - 1].job_id = state.rows[0].job_id;
        if (state.count == 1) {
            state.rows[1] = state.rows[0];
            state.count = 2;
        }
    }
    // Every job names a product, so the faulted one writes the member.
    if (fault == .id) for (state.rows[0..state.count]) |*job| {
        job.product_type_id = @max(job.product_type_id, 1);
    };
    const body = writeList(random, state, if (fault == .too_many or fault == .twice) null else fault) catch return error.Mismatch;
    const expected: jobs.ParseError = switch (fault) {
        .too_many => error.TooMany,
        .status => error.NameInvalid,
        .field_missing => error.FieldInvalid,
        .twice => error.Repeated,
        .id => error.IdInvalid,
        .number => error.NumberInvalid,
        .date => error.DateInvalid,
    };
    if (jobs.parseJobs(body, &state.out)) |_| return error.Mismatch else |err| if (err != expected) return error.Mismatch;
    counts.faults[@backingInt(fault)] += 1;
}

fn step(random: std.Random, state: *State, counts: *Counts) Error!void {
    state.count = if (random.uintLessThan(u8, 8) == 0) jobs.jobs_max else random.uintAtMost(u32, 8);
    for (state.rows[0..state.count], 0..) |*job, at| drawJob(random, job, @intCast(at));
    const body = writeList(random, state, null) catch return error.Mismatch;
    try checkClean(state, body, counts);
    switch (random.uintLessThan(u8, 3)) {
        0 => try expectFault(random, state, random.enumValue(Fault), counts),
        1 => try checkBounded(state, body[0..random.uintLessThan(usize, body.len)]),
        else => {
            const at = random.uintLessThan(usize, body.len);
            state.body[at] = random.int(u8);
            try checkBounded(state, state.body[0..body.len]);
        },
    }
    counts.broken += 1;
}

pub fn run(seed: u64) Error!void {
    const static = struct {
        var state: State = .{};
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0x1d_05_70);
    const random = prng.random();
    var counts: Counts = .{};
    const iterations = cc.constants.fuzz_iterations_max / 16;
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        try step(random, &static.state, &counts);
    }
    if (counts.clean == 0 or counts.broken == 0 or counts.full == 0) return error.LimitMissed;
    for (counts.faults) |fault| if (fault == 0) return error.LimitMissed;
    std.debug.print("fuzz industry jobs: {d} iterations, {d} clean, {d} at the limit, {d} broken\n", .{ counts.iterations, counts.clean, counts.full, counts.broken });
}
