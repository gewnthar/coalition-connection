//! A character's industry jobs (roadmap core 78, second half): the bounded parser for
//! GET /characters/{character_id}/industry/jobs, and the words for a job's activity.
//!
//! Job:
//!   Read the list, unpaged and without finished jobs, into at most `jobs_max` jobs. Keep
//!   only what the page and the alerts need: the job's ID, activity, blueprint type,
//!   product type (none for some research), runs, start, end and status. Everything else
//!   is skipped. More jobs than the limit, a value outside its range, a status ESI's spec
//!   doesn't name, or a job given twice, are refused by name, never cut: ESI is outside
//!   data, so nothing here asserts on it.
//!
//!   A job is done when its end has passed and ESI still lists it as active or ready; a
//!   paused one never is, whatever its end says.
//!
//! Inputs:
//!   ESI's answer body (untrusted).
//!
//! Outputs:
//!   Parsed jobs, or one of `ParseError`.
//!
//! Limits (src/constants.zig): industry_jobs_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("../sso/json.zig");
const route = @import("route.zig");
const contracts = @import("contracts.zig");

pub const jobs_max = constants.industry_jobs_max;
pub const id_max = route.id_max;
/// The highest activity number kept: past every activity EVE has named.
pub const activity_max: u16 = 1_000;
/// The most runs one job may name: past any job EVE allows.
pub const runs_max: u32 = 1_000_000_000;

const members_max: u32 = 32;

comptime {
    assert(jobs_max >= 33 and jobs_max <= std.math.maxInt(u8));
    assert(runs_max <= std.math.maxInt(i32));
}

pub const ParseError = error{
    /// Not UTF-8, not JSON of the expected shape, or a value of the wrong type.
    AnswerSyntax,
    /// A required member missing, or a member given twice.
    FieldInvalid,
    /// An object with more than `members_max` members.
    MembersTooMany,
    /// A job, blueprint or product ID outside its range.
    IdInvalid,
    /// An activity or a number of runs outside its range.
    NumberInvalid,
    /// A status ESI's spec doesn't name.
    NameInvalid,
    /// A date that isn't "YYYY-MM-DDTHH:MM:SSZ".
    DateInvalid,
    /// More than `jobs_max` jobs.
    TooMany,
    /// A job given twice.
    Repeated,
};

/// ESI's job statuses, numbered as stored.
pub const Status = enum(u8) {
    active,
    cancelled,
    delivered,
    paused,
    ready,
    reverted,
};

pub const Job = struct {
    job_id: u32 = 0,
    activity: u16 = 0,
    blueprint_type_id: u32 = 0,
    /// 0 when ESI names no product.
    product_type_id: u32 = 0,
    runs: u32 = 0,
    /// Unix seconds.
    start: i64 = 0,
    end: i64 = 0,
    status: Status = .active,

    /// Whether the job is done at `now` (Unix seconds): its end has passed and ESI still
    /// lists it as active or ready.
    pub fn done(job: *const Job, now: i64) bool {
        assert(job.job_id >= 1);
        const result = job.end <= now and (job.status == .active or job.status == .ready);
        assert(!result or job.status != .paused);
        return result;
    }
};

/// The fields the parser requires, for tools/esi_spec_check.zig: an array is looked into
/// for its elements.
pub const spec_fields = [_][]const u8{
    "job_id",     "activity_id", "blueprint_type_id", "product_type_id", "runs",
    "start_date", "end_date",    "status",
};

/// What a job's activity is called in an alert: 1 manufacturing, 3 time research, 4
/// material research, 5 copying, 8 invention, 9 and 11 reactions; any other is a job.
pub fn activityLabel(activity: u16) []const u8 {
    assert(activity <= activity_max);
    const result: []const u8 = switch (activity) {
        1 => "manufacturing",
        3 => "time research",
        4 => "material research",
        5 => "copying",
        8 => "invention",
        9, 11 => "reaction",
        else => "job",
    };
    assert(result.len >= 3);
    return result;
}

const Field = enum(u8) { job_id, activity_id, blueprint_type_id, product_type_id, runs, start_date, end_date, status, unknown };
const field_names = [_][]const u8{ "job_id", "activity_id", "blueprint_type_id", "product_type_id", "runs", "start_date", "end_date", "status" };
/// The fields every job has: all but the product.
const required_mask: u32 = ((1 << field_names.len) - 1) & ~@as(u32, 1 << @backingInt(Field.product_type_id));

comptime {
    assert(field_names.len == @typeInfo(Field).@"enum".field_names.len - 1);
    for (field_names, 0..) |name, index| assert(std.mem.eql(u8, name, @typeInfo(Field).@"enum".field_names[index]));
}

/// Reads the list, an array of jobs, into `out`; returns how many. Each job once.
pub fn parseJobs(body: []const u8, out: *[jobs_max]Job) ParseError!u32 {
    if (body.len >= std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(body)) return error.AnswerSyntax;
    var reader: json.Reader = .init(body);
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u32 = 0;
    while (count <= jobs_max) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == jobs_max) return error.TooMany;
        try parseJob(&reader, &out[count]);
        for (out[0..count]) |*earlier| if (earlier.job_id == out[count].job_id) return error.Repeated;
    } else unreachable;
    reader.end() catch return error.AnswerSyntax;
    assert(count <= jobs_max);
    assert(count == 0 or out[count - 1].job_id >= 1);
    return count;
}

/// The index in `field_names` of the next member's name, `.unknown` (its value skipped)
/// for another, or null at the object's end.
fn nextField(reader: *json.Reader, members: u32) ParseError!?Field {
    assert(members <= members_max);
    assert(reader.at > 0);
    var text: [32]u8 = undefined;
    const len = (reader.member(members == 0, &text) catch return error.AnswerSyntax) orelse return null;
    if (members == members_max) return error.MembersTooMany;
    if (len <= text.len) {
        for (field_names, 0..) |name, index| {
            if (std.mem.eql(u8, name, text[0..len])) return @fromBackingInt(@intCast(index));
        }
    }
    reader.skip() catch return error.AnswerSyntax;
    return .unknown;
}

fn parseJob(reader: *json.Reader, job: *Job) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    job.* = .{};
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextField(reader, members)) |field| : (members += 1) {
        if (field == .unknown) continue;
        const flag = @as(u32, 1) << @intCast(@backingInt(field));
        if ((seen & flag) != 0) return error.FieldInvalid;
        seen |= flag;
        switch (field) {
            .job_id => job.job_id = try readNumber(reader, 1, id_max, error.IdInvalid),
            .activity_id => job.activity = @intCast(try readNumber(reader, 0, activity_max, error.NumberInvalid)),
            .blueprint_type_id => job.blueprint_type_id = try readNumber(reader, 1, id_max, error.IdInvalid),
            .product_type_id => job.product_type_id = try readNumber(reader, 1, id_max, error.IdInvalid),
            .runs => job.runs = try readNumber(reader, 1, runs_max, error.NumberInvalid),
            .start_date => job.start = try readDate(reader),
            .end_date => job.end = try readDate(reader),
            .status => job.status = try readStatus(reader),
            .unknown => unreachable,
        }
    }
    if ((seen & required_mask) != required_mask) return error.FieldInvalid;
    assert(job.job_id >= 1 and job.blueprint_type_id >= 1);
    assert(job.runs >= 1 and job.activity <= activity_max);
}

fn readNumber(reader: *json.Reader, min: u32, max: u32, invalid: ParseError) ParseError!u32 {
    assert(min <= max);
    const value = reader.integer() catch return error.AnswerSyntax;
    if (value < min or value > max) return invalid;
    const result: u32 = @intCast(value);
    assert(result >= min and result <= max);
    return result;
}

fn readDate(reader: *json.Reader) ParseError!i64 {
    const result = contracts.readDate(reader) catch |err| return switch (err) {
        error.DateInvalid => error.DateInvalid,
        else => error.AnswerSyntax,
    };
    assert(result >= 0);
    assert(reader.at > 0);
    return result;
}

fn readStatus(reader: *json.Reader) ParseError!Status {
    if (!reader.atString()) return error.AnswerSyntax;
    var text: [16]u8 = undefined;
    const len = reader.string(&text) catch return error.AnswerSyntax;
    if (len > text.len) return error.NameInvalid;
    const result = std.meta.stringToEnum(Status, text[0..len]) orelse return error.NameInvalid;
    assert(len >= "ready".len);
    assert(std.mem.eql(u8, @tagName(result), text[0..len]));
    return result;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const sample =
    \\[{"activity_id":1,"blueprint_id":1015116533326,"blueprint_location_id":60006382,"blueprint_type_id":691,
    \\"cost":118.01,"duration":548,"end_date":"2026-12-30T10:09:08Z","facility_id":60006382,"installer_id":498338451,
    \\"job_id":229136101,"licensed_runs":200,"output_location_id":60006382,"probability":1,"product_type_id":587,
    \\"runs":10,"start_date":"2026-12-30T10:00:00Z","station_id":60006382,"status":"active"},
    \\{"activity_id":4,"blueprint_id":2,"blueprint_location_id":3,"blueprint_type_id":691,"duration":60,
    \\"end_date":"2026-12-29T10:01:00Z","facility_id":3,"installer_id":4,"job_id":229136102,"output_location_id":3,
    \\"runs":1,"start_date":"2026-12-29T10:00:00Z","station_id":3,"status":"ready"}]
;

test "industry jobs: the list is read, the product optional, and a job is done by its end and status" {
    var out: [jobs_max]Job = undefined;
    const count = try parseJobs(sample, &out);
    try testing.expectEqual(@as(u32, 2), count);
    try testing.expectEqual(@as(u32, 229136101), out[0].job_id);
    try testing.expectEqual(@as(u16, 1), out[0].activity);
    try testing.expectEqual(@as(u32, 587), out[0].product_type_id);
    try testing.expectEqual(@as(u32, 10), out[0].runs);
    try testing.expectEqual(@as(i64, 1_798_625_348), out[0].end);
    try testing.expectEqual(Status.active, out[0].status);
    try testing.expectEqual(@as(u32, 0), out[1].product_type_id);
    try testing.expectEqual(Status.ready, out[1].status);
    try testing.expect(!out[0].done(out[0].end - 1) and out[0].done(out[0].end));
    try testing.expect(out[1].done(out[1].end));
    var paused = out[0];
    paused.status = .paused;
    try testing.expect(!paused.done(paused.end + 86_400));
    var delivered = out[1];
    delivered.status = .delivered;
    try testing.expect(!delivered.done(delivered.end + 1));
    try testing.expectEqual(@as(u32, 0), try parseJobs("[]", &out));
}

test "industry jobs: what is wrong is refused by name" {
    var out: [jobs_max]Job = undefined;
    const job = "{\"job_id\":1,\"activity_id\":1,\"blueprint_type_id\":2,\"runs\":1,\"start_date\":\"2026-01-01T00:00:00Z\",\"end_date\":\"2026-01-01T00:00:01Z\",\"status\":\"active\"";
    try testing.expectEqual(@as(u32, 1), try parseJobs("[" ++ job ++ "}]", &out));
    try testing.expectError(error.Repeated, parseJobs("[" ++ job ++ "}," ++ job ++ "}]", &out));
    try testing.expectError(error.FieldInvalid, parseJobs("[" ++ job ++ ",\"runs\":2}]", &out));
    try testing.expectError(error.FieldInvalid, parseJobs("[{\"job_id\":1}]", &out));
    try testing.expectError(error.NameInvalid, parseJobs("[" ++ job[0 .. job.len - "active\"".len] ++ "done\"}]", &out));
    try testing.expectError(error.IdInvalid, parseJobs("[" ++ job ++ ",\"product_type_id\":0}]", &out));
    try testing.expectError(error.IdInvalid, parseJobs("[" ++ job ++ ",\"product_type_id\":2147483648}]", &out));
    try testing.expectError(error.NumberInvalid, parseJobs("[{\"runs\":0}]", &out));
    try testing.expectError(error.NumberInvalid, parseJobs("[{\"activity_id\":1001}]", &out));
    try testing.expectError(error.DateInvalid, parseJobs("[{\"end_date\":\"2026-01-01\"}]", &out));
    try testing.expectError(error.AnswerSyntax, parseJobs("{}", &out));
    try testing.expectError(error.AnswerSyntax, parseJobs("[" ++ job ++ "}", &out));
    // One past the limit is refused, never cut; the limit itself is read.
    const static = struct {
        var body: [(jobs_max + 1) * 200]u8 = undefined;
    };
    try testing.expectError(error.TooMany, parseJobs(writeList(&static.body, jobs_max + 1), &out));
    try testing.expectEqual(jobs_max, try parseJobs(writeList(&static.body, jobs_max), &out));
}

/// A list of `count` running jobs, numbered from 1.
fn writeList(buffer: []u8, count: u32) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeByte('[') catch unreachable;
    for (0..count) |index| {
        if (index > 0) writer.writeByte(',') catch unreachable;
        writer.print("{{\"job_id\":{d},\"activity_id\":1,\"blueprint_type_id\":2,\"runs\":1,\"start_date\":\"2026-01-01T00:00:00Z\",\"end_date\":\"2026-01-01T00:00:01Z\",\"status\":\"active\"}}", .{index + 1}) catch unreachable;
    }
    writer.writeByte(']') catch unreachable;
    return writer.buffered();
}

test "industry jobs: each activity's words" {
    try testing.expectEqualStrings("manufacturing", activityLabel(1));
    try testing.expectEqualStrings("time research", activityLabel(3));
    try testing.expectEqualStrings("material research", activityLabel(4));
    try testing.expectEqualStrings("copying", activityLabel(5));
    try testing.expectEqualStrings("invention", activityLabel(8));
    try testing.expectEqualStrings("reaction", activityLabel(9));
    try testing.expectEqualStrings("reaction", activityLabel(11));
    try testing.expectEqualStrings("job", activityLabel(7));
    try testing.expectEqualStrings("job", activityLabel(0));
}
