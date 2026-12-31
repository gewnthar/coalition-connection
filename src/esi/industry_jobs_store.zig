//! What a character's industry jobs keep in Postgres (roadmap core 78, second half):
//! migration 32's table of jobs, the statement that stores one read whole, and the words
//! for My characters' card.
//!
//! Job:
//!   `character_industry_jobs` holds each character's jobs as ESI last listed them: ID,
//!   activity, blueprint and product type, runs, start, end and status. `StoreJobs` writes
//!   one read in one statement, as the skill queue is written: upsert what came, delete
//!   what didn't, and the esi_reads row that vouches for it, only while the character still
//!   has its token, the scope and its person's tick of Industry jobs (it locks both rows
//!   first, so a delete either waits for it or makes it write nothing).
//!
//!   esi_reads has no link to characters, so triggers delete the jobs and their esi_reads
//!   row whenever the character, its token or its person's tick goes; a new grant clears
//!   the refused mark.
//!
//! Inputs:
//!   Parsed jobs (src/esi/industry_jobs.zig).
//!
//! Outputs:
//!   Statement texts and their parameters, written into `Texts`.
//!
//! Limits (src/constants.zig): industry_jobs_max.

const std = @import("std");
const assert = std.debug.assert;
const query = @import("../pg/query.zig");
const scopes = @import("../sso/scopes.zig");
const features = @import("../users/features.zig");
const route = @import("route.zig");
const parts = @import("character_parts.zig");
const industry_jobs = @import("industry_jobs.zig");

const Job = industry_jobs.Job;
pub const jobs_max = industry_jobs.jobs_max;
pub const part: parts.Part = .industry_jobs;
/// The feature whose tick lets the jobs be read.
pub const feature_id: u8 = part.feature();
pub const route_number: u8 = @backingInt(part.routeOf());
pub const scope_mask: scopes.Mask = part.scope();
/// The statuses that count as running or waiting to be delivered.
pub const status_active: u8 = @backingInt(industry_jobs.Status.active);
pub const status_ready: u8 = @backingInt(industry_jobs.Status.ready);

comptime {
    assert((features.byId(feature_id) catch unreachable).scopes == scope_mask);
    // The routes esi_reads took before, and this one.
    assert(route_number == 21 and @backingInt(route.Route.corporation_projects) == 19);
    assert(std.enums.values(industry_jobs.Status).len == 6);
}

/// Migration 32's table of jobs, with the triggers that forget them.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE esi_reads DROP CONSTRAINT esi_reads_route_check,
    \\    ADD CONSTRAINT esi_reads_route_check CHECK (route BETWEEN 0 AND 6 OR route IN (8, 9, 15, 17, 18, 19, {[route]d}));
    \\CREATE TABLE character_industry_jobs (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    job_id int8 NOT NULL CHECK (job_id BETWEEN 1 AND {[id]d}),
    \\    activity int2 NOT NULL CHECK (activity BETWEEN 0 AND {[activity]d}),
    \\    blueprint_type_id int8 NOT NULL CHECK (blueprint_type_id BETWEEN 1 AND {[id]d}),
    \\    product_type_id int8 CHECK (product_type_id BETWEEN 1 AND {[id]d}),
    \\    runs int4 NOT NULL CHECK (runs BETWEEN 1 AND {[runs]d}),
    \\    starts_at timestamptz NOT NULL,
    \\    ends_at timestamptz NOT NULL,
    \\    status int2 NOT NULL CHECK (status BETWEEN 0 AND {[status]d}),
    \\    PRIMARY KEY (character_id, job_id)
    \\);
    \\CREATE FUNCTION industry_jobs_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM character_industry_jobs WHERE character_id = ANY (ids);
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = ANY (ids);
    \\$forget$;
    \\CREATE FUNCTION industry_jobs_gone() RETURNS trigger LANGUAGE plpgsql AS $gone$
    \\BEGIN
    \\    PERFORM industry_jobs_forget(ARRAY[OLD.character_id]);
    \\    RETURN NULL;
    \\END
    \\$gone$;
    \\CREATE TRIGGER industry_jobs_token_gone AFTER DELETE ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION industry_jobs_gone();
    \\CREATE TRIGGER industry_jobs_character_gone AFTER DELETE ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION industry_jobs_gone();
    \\CREATE FUNCTION industry_jobs_unticked() RETURNS trigger LANGUAGE plpgsql AS $unticked$
    \\BEGIN
    \\    IF OLD.feature = {[feature]d} THEN
    \\        PERFORM industry_jobs_forget(ARRAY(SELECT character_id FROM characters WHERE user_id = OLD.user_id));
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$unticked$;
    \\CREATE TRIGGER industry_jobs_tick_gone AFTER DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION industry_jobs_unticked();
    \\CREATE FUNCTION industry_jobs_granted() RETURNS trigger LANGUAGE plpgsql AS $granted$
    \\BEGIN
    \\    UPDATE esi_reads SET refused_at = NULL WHERE route = {[route]d} AND subject = NEW.character_id
    \\        AND refused_at IS NOT NULL;
    \\    RETURN NULL;
    \\END
    \\$granted$;
    \\CREATE TRIGGER industry_jobs_regranted AFTER UPDATE OF scopes ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION industry_jobs_granted()
, .{
    .route = route_number,
    .id = route.id_max,
    .activity = industry_jobs.activity_max,
    .runs = industry_jobs.runs_max,
    .status = std.enums.values(industry_jobs.Status).len - 1,
    .feature = feature_id,
});

/// The lock the store takes first: the character's token and its person's tick, while
/// the character is person $12's and its token holds the scope.
const guard = std.fmt.comptimePrint("WITH ok AS (SELECT t.character_id FROM esi_tokens t JOIN characters c ON c.character_id = t.character_id " ++
    "JOIN user_features f ON f.user_id = c.user_id AND f.feature = {d} WHERE t.character_id = $1 AND c.user_id = $12 " ++
    "AND t.scopes & {d} = {d} FOR SHARE OF t, f), ", .{ feature_id, scope_mask, scope_mask });

/// One read of character $1 of person $12, ETag $2 and Expires $3 (Unix seconds): lists of
/// the jobs' IDs $4, activities $5, blueprint types $6, product types $7 (an empty field for
/// none), runs $8, starts $9, ends $10 and statuses $11. Jobs not listed go. Returns the
/// character's ID, or no row when the guard found none.
pub const StoreJobs = query.Statement(
    guard ++ "kept AS (INSERT INTO character_industry_jobs (character_id, job_id, activity, blueprint_type_id, product_type_id, runs, " ++
        "starts_at, ends_at, status) SELECT ok.character_id, j.id, j.activity, j.blueprint, j.product, j.runs, to_timestamp(j.starts), " ++
        "to_timestamp(j.ends), j.status FROM ok, unnest(string_to_array($4, ',')::int8[], string_to_array($5, ',')::int2[], " ++
        "string_to_array($6, ',')::int8[], string_to_array($7, ',', '')::int8[], string_to_array($8, ',')::int4[], " ++
        "string_to_array($9, ',')::int8[], string_to_array($10, ',')::int8[], string_to_array($11, ',')::int2[]) " ++
        "AS j(id, activity, blueprint, product, runs, starts, ends, status) ON CONFLICT (character_id, job_id) DO UPDATE SET " ++
        "activity = EXCLUDED.activity, blueprint_type_id = EXCLUDED.blueprint_type_id, product_type_id = EXCLUDED.product_type_id, " ++
        "runs = EXCLUDED.runs, starts_at = EXCLUDED.starts_at, ends_at = EXCLUDED.ends_at, status = EXCLUDED.status), " ++
        "dropped AS (DELETE FROM character_industry_jobs WHERE character_id IN (SELECT character_id FROM ok) " ++
        "AND job_id <> ALL (string_to_array($4, ',')::int8[])), " ++
        std.fmt.comptimePrint("vouched AS (INSERT INTO esi_reads (route, subject, page, etag, expires_at, read_at, refused_at) " ++
            "SELECT {d}, character_id, 0, $2, to_timestamp($3), now(), NULL FROM ok ON CONFLICT (route, subject, page) DO UPDATE SET " ++
            "etag = EXCLUDED.etag, expires_at = EXCLUDED.expires_at, read_at = now(), refused_at = NULL RETURNING subject) ", .{route_number}) ++
        "SELECT subject FROM vouched",
    &.{ .int8, .text, .int8, .text, .text, .text, .text, .text, .text, .text, .text, .int8 },
    &.{.int8},
);

/// The columns My characters reads for a character `c` at $now: jobs running, jobs done
/// and waiting to be delivered, and the next end of a running one (Unix seconds, null for
/// none). A paused job is neither. They come from `card_lateral`, joined after `c`.
pub const card_columns = "ij.running, ij.done, ij.next";

/// The one read of a character's jobs that `card_columns` names: a lateral join, so the
/// jobs are looked up once a character rather than once a column.
pub const card_lateral = std.fmt.comptimePrint(" LEFT JOIN LATERAL (SELECT count(*) FILTER (WHERE j.status = {[active]d} AND j.ends_at > now()) AS running, " ++
    "count(*) FILTER (WHERE j.status IN ({[active]d}, {[ready]d}) AND j.ends_at <= now()) AS done, " ++
    "extract(epoch FROM min(j.ends_at) FILTER (WHERE j.status = {[active]d} AND j.ends_at > now()))::int8 AS next " ++
    "FROM character_industry_jobs j WHERE j.character_id = c.character_id) ij ON true", .{
    .active = status_active,
    .ready = status_ready,
});

/// Bytes of one list: every job as its longest decimal and a comma.
const list_size_max: u32 = jobs_max * ("7289654399".len + 1);

/// The lists one store writes.
pub const Texts = struct {
    lens: [8]u32 = @splat(0),
    bytes: [8][list_size_max]u8 = undefined,

    fn add(texts: *Texts, list: u8, index: u32, value: ?i64) void {
        assert(list < texts.lens.len and texts.lens[list] <= list_size_max);
        assert(value == null or (value.? >= 0 and value.? <= 9_999_999_999));
        // One entry, a comma and the longest value, takes no more than each job's room,
        // and the list has that room left: it holds at most `jobs_max` entries.
        comptime assert(1 + std.fmt.count("{d}", .{9_999_999_999}) <= list_size_max / jobs_max);
        assert(list_size_max - texts.lens[list] >= list_size_max / jobs_max);
        var writer: std.Io.Writer = .fixed(texts.bytes[list][texts.lens[list]..]);
        if (index > 0) writer.writeByte(',') catch unreachable;
        if (value) |number| writer.print("{d}", .{number}) catch unreachable;
        texts.lens[list] += @intCast(writer.end);
        assert(texts.lens[list] <= list_size_max);
    }

    fn slice(texts: *const Texts, list: u8) []const u8 {
        assert(list < texts.lens.len);
        assert(texts.lens[list] <= list_size_max);
        return texts.bytes[list][0..texts.lens[list]];
    }
};

/// `StoreJobs`' parameters for one read, its lists written into `texts`.
pub fn jobsParameters(character_id: u32, user_id: u64, etag: ?[]const u8, expires: i64, list: []const Job, texts: *Texts) StoreJobs.Parameters {
    assert(character_id >= 1 and character_id <= route.id_max);
    assert(user_id >= 1 and user_id <= std.math.maxInt(i64));
    assert(list.len <= jobs_max);
    texts.lens = @splat(0);
    for (list, 0..) |job, at| {
        const index: u32 = @intCast(at);
        texts.add(0, index, job.job_id);
        texts.add(1, index, job.activity);
        texts.add(2, index, job.blueprint_type_id);
        texts.add(3, index, if (job.product_type_id == 0) null else job.product_type_id);
        texts.add(4, index, job.runs);
        texts.add(5, index, job.start);
        texts.add(6, index, job.end);
        texts.add(7, index, @backingInt(job.status));
    }
    var result: StoreJobs.Parameters = undefined;
    result[0] = .{ .int8 = character_id };
    result[1] = if (etag) |text| .{ .text = text } else null;
    result[2] = .{ .int8 = expires };
    for (0..8) |list_index| result[3 + list_index] = .{ .text = texts.slice(@intCast(list_index)) };
    result[11] = .{ .int8 = @intCast(user_id) };
    return result;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "industry jobs store: one read in one statement, guarded, and migration 32 forgets" {
    try testing.expect(std.mem.find(u8, StoreJobs.text, "f.feature = 7 WHERE t.character_id = $1 AND c.user_id = $12 AND t.scopes & 8192 = 8192 FOR SHARE OF t, f") != null);
    try testing.expect(std.mem.find(u8, StoreJobs.text, "job_id <> ALL (string_to_array($4, ',')::int8[])") != null);
    try testing.expect(std.mem.find(u8, StoreJobs.text, "SELECT 21, character_id, 0, $2, to_timestamp($3)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "route IN (8, 9, 15, 17, 18, 19, 21)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "IF OLD.feature = 7 THEN") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "DELETE FROM esi_reads WHERE route = 21 AND subject = ANY (ids)") != null);
    try testing.expect(std.mem.find(u8, card_lateral, "j.status IN (0, 4) AND j.ends_at <= now()") != null);
}

test "industry jobs store: the lists hold each job, a missing product as an empty field" {
    var texts: Texts = .{};
    const list = [_]Job{
        .{ .job_id = 7, .activity = 1, .blueprint_type_id = 691, .product_type_id = 587, .runs = 10, .start = 1_800_000_000, .end = 1_800_000_548, .status = .active },
        .{ .job_id = 8, .activity = 4, .blueprint_type_id = 691, .runs = 1, .start = 1_800_000_000, .end = 1_800_000_060, .status = .ready },
    };
    const parameters = jobsParameters(90_000_001, 4, "\"e\"", 1_800_000_300, &list, &texts);
    try testing.expectEqual(@as(i64, 90_000_001), parameters[0].?.int8);
    try testing.expectEqualStrings("\"e\"", parameters[1].?.text);
    try testing.expectEqualStrings("7,8", parameters[3].?.text);
    try testing.expectEqualStrings("1,4", parameters[4].?.text);
    try testing.expectEqualStrings("587,", parameters[6].?.text);
    try testing.expectEqualStrings("0,4", parameters[10].?.text);
    try testing.expectEqual(@as(i64, 4), parameters[11].?.int8);
    // None at all is an empty list, which deletes every job.
    const none = jobsParameters(90_000_001, 4, null, 1, &.{}, &texts);
    try testing.expectEqualStrings("", none[3].?.text);
    try testing.expect(none[1] == null);
    // The longest list fits.
    var longest: [jobs_max]Job = @splat(.{ .job_id = route.id_max, .activity = industry_jobs.activity_max, .blueprint_type_id = route.id_max, .product_type_id = route.id_max, .runs = industry_jobs.runs_max, .start = 7_289_654_399, .end = 7_289_654_399, .status = .reverted });
    for (&longest, 0..) |*job, at| job.job_id = @intCast(route.id_max - at);
    const full = jobsParameters(1, 1, null, 1, &longest, &texts);
    try testing.expect(full[8].?.text.len == jobs_max * 11 - 1);
}
