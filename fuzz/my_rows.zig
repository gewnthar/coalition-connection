//! Fuzz target for the My characters pages' rows read back from Postgres
//! (`cc.users.my_characters`).
//!
//! Each iteration writes one list row as the statement sends it, with a drawn ID, name,
//! wallet and read time, and must read it back exactly. Then one byte of it is changed: the
//! row must be refused with a named error or read with every value inside its bounds (IDs
//! 1 to 2^31 - 1, levels 0 to 5, no negative count, names that fit). The same is done for
//! a detail row, whose kind decides between a skill and a queue entry.
//!
//! The run fails with `error.LimitMissed` unless rows were read clean, changed rows were
//! both refused and taken, and both kinds of detail row came up. Every loop is bounded; a
//! failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const mine = cc.users.my_characters;

pub const Error = error{ Mismatch, LimitMissed };

const Counts = struct {
    iterations: u32 = 0,
    clean: u32 = 0,
    refused: u32 = 0,
    taken: u32 = 0,
    skills: u32 = 0,
    queued: u32 = 0,
};

fn checkMine(row: *const mine.Mine) Error!void {
    if (row.id == 0 or row.id > mine.id_max) return error.Mismatch;
    if (row.name_len == 0 or row.name_len > row.name.len) return error.Mismatch;
    for ([_]u32{ row.corporation_id, row.alliance_id, row.training_id, row.system_id, row.station_id, row.ship_type_id }) |id| {
        if (id > mine.id_max) return error.Mismatch;
    }
    if (row.training_level > 5) return error.Mismatch;
    if (row.total_sp) |sp| if (sp < 0) return error.Mismatch;
    if (row.ship_name_len > row.ship_name.len) return error.Mismatch;
    for (row.stored) |stored| if ((stored.read_at == null) and stored.expires_at != 0) return error.Mismatch;
}

fn stepList(random: std.Random, job: *mine.Job, built: *mine.TestRow, counts: *Counts) Error!void {
    const id: i64 = random.intRangeAtMost(i64, 1, mine.id_max);
    var name: [16]u8 = undefined;
    const name_text = std.fmt.bufPrint(&name, "Pilot {d}", .{random.uintLessThan(u32, 100_000)}) catch unreachable;
    const wallet: ?i64 = if (random.boolean()) random.int(i64) else null;
    const read_at: ?i64 = if (random.boolean()) random.intRangeAtMost(i64, 0, 4_000_000_000) else null;
    mine.testListRow(built, id, name_text, wallet, read_at);
    job.init(7, 0);
    var row = built.row();
    job.takeRow(&row) catch return error.Mismatch;
    const got = &job.rows[0];
    if (got.id != id or !std.mem.eql(u8, got.nameSlice(), name_text) or got.wallet_cents != wallet) return error.Mismatch;
    if (got.stored[0].read_at != read_at) return error.Mismatch;
    counts.clean += 1;
    // One byte changed, past the column count.
    built.buffer[2 + random.uintLessThan(u32, built.at - 2)] = random.int(u8);
    job.init(7, 0);
    var changed = built.row();
    job.takeRow(&changed) catch {
        counts.refused += 1;
        return;
    };
    try checkMine(&job.rows[0]);
    counts.taken += 1;
}

fn stepDetail(random: std.Random, job: *mine.Job, built: *mine.TestRow, counts: *Counts) Error!void {
    built.* = .{};
    built.int(i16, random.intRangeAtMost(i16, 0, 3));
    built.int(i64, random.intRangeAtMost(i64, -1, mine.id_max + 1));
    if (random.boolean()) built.text("Gunnery") else built.null_();
    built.int(i16, random.intRangeAtMost(i16, -1, 6));
    built.int(i16, random.intRangeAtMost(i16, -1, 300));
    if (random.boolean()) built.int(i64, random.intRangeAtMost(i64, -5, 1_000_000)) else built.null_();
    built.null_();
    if (random.boolean()) built.int(i64, random.int(i64)) else built.null_();
    if (random.boolean()) built.buffer[2 + random.uintLessThan(u32, built.at - 2)] = random.int(u8);
    job.init(7, 1);
    job.phase = .detailing;
    var row = built.row();
    job.takeDetail(&row) catch return;
    if (job.skills_len == 1) {
        const skill = job.skills[0];
        if (skill.id == 0 or skill.id > mine.id_max or skill.trained > 5 or skill.active > 5 or skill.points < 0) return error.Mismatch;
        counts.skills += 1;
    } else if (job.queue_len == 1) {
        const entry = job.queue[0];
        if (entry.id == 0 or entry.id > mine.id_max or entry.level > 5 or entry.position >= mine.queue_max) return error.Mismatch;
        counts.queued += 1;
    } else return error.Mismatch;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x3711_3711_3711_3711);
    const random = prng.random();
    const static = struct {
        var job: mine.Job = undefined;
        var built: mine.TestRow = .{};
    };
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        const stepped = if (counts.iterations % 2 == 0)
            stepList(random, &static.job, &static.built, &counts)
        else
            stepDetail(random, &static.job, &static.built, &counts);
        stepped catch |err| {
            std.debug.print("fuzz my_rows: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz my_rows: seed={d} clean={d} refused={d} taken={d} skills={d} queued={d}\n", .{ seed, counts.clean, counts.refused, counts.taken, counts.skills, counts.queued });
    if (counts.clean == 0 or counts.refused == 0 or counts.taken == 0) return error.LimitMissed;
    if (counts.skills == 0 or counts.queued == 0) return error.LimitMissed;
}
