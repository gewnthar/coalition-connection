//! What needs the pilot now (roadmap core 92): the front page's list, written from one
//! read (src/users/today.zig).
//!
//!   One list across all of a signed-in pilot's characters, the most urgent kind first:
//!   no access (no token), extractors stopped, dens reinforced, a skill queue empty or paused, jobs
//!   done and not delivered, storage full, contracts waiting for them or ending within a
//!   day, a queue ending within a day, den operations open, industry slots free, a
//!   training plan with none of its levels in the queue, and the setup checklist's open steps.
//!   Each line says what, who and since or until when, and links to the page that deals
//!   with it; lines of one kind fold together with a count, in details and summary.
//!
//!   It judges nothing itself: each kind asks the code its own page uses (the industry
//!   page's statuses and slots, the colonies' judge, the contracts' and dens' open states
//!   in the read), so two pages never disagree. A part not read, not granted or not ticked
//!   says nothing: a queue never read is never "empty". With nothing to do it says so, and
//!   says when the oldest read behind it was made.

const std = @import("std");
const assert = std.debug.assert;
const fits = @import("../fits.zig");
const html = @import("../html/root.zig");
const tz = @import("../tz/root.zig");
const users = @import("../users/root.zig");
const slots = @import("../industry/slots.zig");
const today = @import("../users/today.zig");
const colony_state = @import("../users/colony_state.zig");
const industry_page = @import("industry_page.zig");
const mine_page = @import("my_characters_page.zig");

const Job = today.Job;
const Row = today.Row;
const soon_s = today.soon_s;

/// What a line is about, the most urgent first: the page writes the kinds in this order.
pub const Kind = enum(u8) {
    access_lost,
    extractor_stopped,
    den_reinforced,
    queue_empty,
    queue_paused,
    jobs_done,
    storage_full,
    contract_waiting,
    contract_ending,
    queue_ending,
    den_operations,
    slots_free,
    plan_unqueued,
};

pub const kinds = std.enums.values(Kind);

pub const Line = struct {
    count: u32,
    at: ?i64,
};

/// What the list says of the character in `row` for `kind`, or null for nothing. The
/// colonies' kinds need the planets read.
pub fn judge(job: *const Job, row: *const Row, kind: Kind) ?Line {
    assert(job.done and job.failure == null);
    assert(row.who.id > 0);
    const who = &row.who;
    const now = job.now;
    return switch (kind) {
        .access_lost => if (who.scopes == null) .{ .count = 1, .at = null } else null,
        .extractor_stopped => colonies(job, who.id, .extractor_stopped),
        .storage_full => colonies(job, who.id, .storage_full),
        .den_reinforced => if (row.reinforced > 0) .{ .count = row.reinforced, .at = row.reinforced_first } else null,
        .den_operations => if (row.operations > 0) .{ .count = row.operations, .at = row.operations_first } else null,
        .contract_waiting => if (row.waiting > 0) .{ .count = row.waiting, .at = row.waiting_first } else null,
        .contract_ending => if (row.ending > 0) .{ .count = row.ending, .at = row.ending_first } else null,
        .queue_empty, .queue_paused, .queue_ending, .plan_unqueued => judgeQueue(job, row, kind, now),
        .jobs_done, .slots_free => judgeJobs(job, row, kind, now),
    };
}

/// The skill queue's kinds, only from a queue read: never "empty" from one not read.
fn judgeQueue(job: *const Job, row: *const Row, kind: Kind, now: i64) ?Line {
    assert(kind == .queue_empty or kind == .queue_paused or kind == .queue_ending or kind == .plan_unqueued);
    assert(row.queue_unfinished > 0 or !row.queue_paused);
    const status = industry_page.partStatus(&row.who, .skillqueue, job.head.skills_ticked, row.queue, false, now);
    if (status != .age) return null;
    const ends = row.queue_ends;
    return switch (kind) {
        .queue_empty => if (row.queue_unfinished == 0) .{ .count = 1, .at = null } else null,
        .queue_paused => if (row.queue_paused) .{ .count = row.queue_unfinished, .at = null } else null,
        .queue_ending => if (!row.queue_paused and ends != null and ends.? - now <= soon_s) .{ .count = 1, .at = ends } else null,
        .plan_unqueued => if (row.who.plan_left > 0 and row.plan_queued == 0) .{ .count = row.who.plan_left, .at = null } else null,
        else => unreachable,
    };
}

/// Jobs done and slots free, as the industry page counts them, from reads it would show.
fn judgeJobs(job: *const Job, row: *const Row, kind: Kind, now: i64) ?Line {
    assert(kind == .jobs_done or kind == .slots_free);
    assert(row.who.id > 0);
    const who = &row.who;
    const jobs = industry_page.partStatus(who, .industry_jobs, job.head.jobs_ticked, who.jobs, false, now);
    if (jobs != .age) return null;
    if (kind == .jobs_done) {
        var done: u32 = 0;
        for (who.done) |count| done += count;
        return if (done > 0) .{ .count = done, .at = row.first_done } else null;
    }
    const skills = industry_page.partStatus(who, .skills, job.head.skills_ticked, who.skills, false, now);
    if (skills != .age) return null;
    var free: u32 = 0;
    // The three meters of slots that jobs hold, as the industry page's rows read them.
    for (slots.classes[0 .. slots.meters.len - 1], slots.meters[0 .. slots.meters.len - 1]) |class, meter| {
        const available = slots.available(meter, &who.levels);
        const used = who.held[@backingInt(class)];
        if (available > used) free += available - used;
    }
    return if (free > 0) .{ .count = free, .at = null } else null;
}

/// The character's colonies in `state`, as the planets page judges them, with the
/// earliest extractor end among them.
fn colonies(job: *const Job, id: u32, state: colony_state.State) ?Line {
    assert(id > 0);
    assert(state == .extractor_stopped or state == .storage_full);
    if (!job.planets_read) return null;
    const lines = job.planets.lines[0..job.planets.count];
    var count: u32 = 0;
    var at: ?i64 = null;
    for (lines, 0..) |*line, index| {
        if (line.kind != .colony or line.character_id != id) continue;
        if (colony_state.judge(lines[index..colony_state.colonyEnd(lines, index)], job.now) != state) continue;
        count += 1;
        if (line.first_end) |end| at = if (at) |earlier| @min(earlier, end) else end;
    }
    if (count == 0) return null;
    return .{ .count = count, .at = if (state == .extractor_stopped) at else null };
}

/// The oldest read behind the list, Unix seconds; null when nothing was read.

// ---- Words -------------------------------------------------------------------------------

/// How a kind reads: its title, the page that deals with it, what it counts and whether
/// its time is a start or an end.
const Words = struct {
    title: []const u8,
    link: html.render.Markup,
    one: []const u8,
    many: []const u8,
    at: []const u8,
    /// Written after the name of a kind that counts nothing.
    note: []const u8 = "",
};

const characters_link = html.markup("<a href=\"/characters\">");
const planets_link = html.markup("<a href=\"/planets\">");
const dens_link = html.markup("<a href=\"/dens\">");
const mine_link = html.markup("<a href=\"/my-characters\">");
const industry_link = html.markup("<a href=\"/industry\">");
const contracts_link = html.markup("<a href=\"/contracts\">");
const stockpiles_link = html.markup("<a href=\"/stockpiles\">");

/// By kind, in `Kind`'s order. An empty `one` writes no count.
const words = [_]Words{
    .{ .title = "No access", .link = characters_link, .one = "", .many = "", .at = "", .note = ": no token is kept, so nothing of it is read; log in with it to grant access" },
    .{ .title = "Extractors stopped", .link = planets_link, .one = " colony", .many = " colonies", .at = ", since " },
    .{ .title = "Dens reinforced", .link = dens_link, .one = " den", .many = " dens", .at = ", until " },
    .{ .title = "Skill queue empty", .link = mine_link, .one = "", .many = "", .at = "", .note = ": nothing training" },
    .{ .title = "Skill queue paused", .link = mine_link, .one = " skill waiting", .many = " skills waiting", .at = "" },
    .{ .title = "Jobs done, not delivered", .link = industry_link, .one = " job", .many = " jobs", .at = ", since " },
    .{ .title = "Storage full", .link = planets_link, .one = " colony", .many = " colonies", .at = "" },
    .{ .title = "Contracts waiting for you", .link = contracts_link, .one = " contract", .many = " contracts", .at = ", the first until " },
    .{ .title = "Contracts ending within a day", .link = contracts_link, .one = " contract", .many = " contracts", .at = ", the first until " },
    .{ .title = "Skill queue ends within a day", .link = mine_link, .one = "", .many = "", .at = "", .note = ": the last skill ends " },
    .{ .title = "Den operations open", .link = dens_link, .one = " operation", .many = " operations", .at = ", the first until " },
    .{ .title = "Industry slots free", .link = industry_link, .one = " slot", .many = " slots", .at = "" },
    .{ .title = "Training plan: none of it in the queue", .link = mine_link, .one = " level left", .many = " levels left", .at = "" },
};

comptime {
    assert(words.len == kinds.len);
}

/// Lines of one kind written; the rest are counted.
pub const lines_shown_max: u32 = 20;

/// The home page's setup line: items done of those in all, while some are missing.
pub const Setup = struct { done: u8, total: u8 };

const section_start = html.markup("<h2>What needs you</h2>\n");
const paragraph_start = html.markup("<p>");
const paragraph_end = html.markup("</p>\n");
const details_start = html.markup("<details>\n<summary>");
const summary_end = html.markup("</summary>\n<ul>\n");
const details_end = html.markup("</ul>\n</details>\n");
const item_start = html.markup("<li>");
const item_end = html.markup("</li>\n");
const anchor_end = html.markup("</a>");
const name_start = html.markup("<strong>");
const name_end = html.markup("</strong>");
const setup_start = html.markup("<p><a href=\"/account\">Setup</a>: ");
const unread = html.markup("<p>What needs you couldn't be read just now; the pages below still show it.</p>\n");
const nothing = html.markup("<p>Nothing needs you now.");
const nothing_end = html.markup("</p>\n");

/// The longest words a line writes after the name: a count, a kind's words and a time.
const line_words_max: u32 = blk: {
    var longest: u32 = 0;
    for (words) |kind_words| longest = @max(longest, @as(u32, @intCast(kind_words.many.len + kind_words.at.len + kind_words.note.len)));
    break :blk longest + 10 + 32;
};
const line_size_max: u32 = item_start.trusted_bytes.len + name_start.trusted_bytes.len +
    users.name_size_max * html.render.escape_expansion_max + name_end.trusted_bytes.len + 2 + line_words_max + item_end.trusted_bytes.len;
const kind_size_max: u32 = details_start.trusted_bytes.len + 32 + 64 +
    anchor_end.trusted_bytes.len + 32 + summary_end.trusted_bytes.len + (lines_shown_max + 1) * line_size_max + details_end.trusted_bytes.len;

/// The longest list: every kind at its longest, the setup line and the last sentence.
pub const size_max: u32 = section_start.trusted_bytes.len + kinds.len * kind_size_max + setup_start.trusted_bytes.len + 32 +
    unread.trusted_bytes.len + nothing.trusted_bytes.len + 96 + nothing_end.trusted_bytes.len;

/// What the list is written from: the read, unless it failed; the setup counts while
/// something is missing; and the pilot's timezone.
pub const View = struct {
    job: ?*const Job,
    setup: ?Setup,
    zone: ?*const tz.Zone,
};

/// Writes the list: each kind with a line, the setup line, or that nothing needs them.
pub fn write(writer: *html.Writer, view: *const View) html.render.Error!void {
    assert(writer.context == .text);
    assert(view.setup == null or view.setup.?.done < view.setup.?.total);
    try writer.raw(section_start);
    var any = view.setup != null;
    if (view.job) |job| {
        for (kinds) |kind| {
            if (try writeKind(writer, job, kind, view.zone)) any = true;
        }
        if (try writeShort(writer, job)) any = true;
    } else try writer.raw(unread);
    if (view.setup) |counts| {
        var digits: [32]u8 = undefined;
        try writer.raw(setup_start);
        try writer.text(fits.print(&digits, "{d} of {d} done", .{ counts.done, counts.total }));
        try writer.raw(paragraph_end);
    }
    if (any) return;
    const job = view.job orelse return;
    try writer.raw(nothing);
    var text: [32]u8 = undefined;
    if (today.oldest(job)) |at| {
        try writer.text(" The oldest read behind this list was made ");
        try writer.text(mine_page.timeText(&text, view.zone, at));
        try writer.text(".");
    } else try writer.text(" Nothing has been read from EVE yet.");
    try writer.raw(nothing_end);
    assert(writer.context == .text);
}

/// Writes one kind's lines, folded when there are several; whether it had any.
fn writeKind(writer: *html.Writer, job: *const Job, kind: Kind, zone: ?*const tz.Zone) html.render.Error!bool {
    assert(writer.context == .text);
    assert(job.done and job.failure == null);
    const rows = job.slice();
    var count: u32 = 0;
    var only: ?*const Row = null;
    for (rows) |*row| {
        if (judge(job, row, kind) == null) continue;
        count += 1;
        only = row;
    }
    if (count == 0) return false;
    const kind_words = &words[@backingInt(kind)];
    if (count == 1) {
        try writer.raw(paragraph_start);
        try writeTitle(writer, kind);
        try writer.text(": ");
        try writeLine(writer, kind_words, only.?, judge(job, only.?, kind).?, zone);
        try writer.raw(paragraph_end);
        return true;
    }
    var digits: [40]u8 = undefined;
    try writer.raw(details_start);
    try writeTitle(writer, kind);
    try writer.text(fits.print(&digits, ": {d} characters", .{count}));
    try writer.raw(summary_end);
    var shown: u32 = 0;
    for (rows) |*row| {
        const line = judge(job, row, kind) orelse continue;
        if (shown == lines_shown_max) break;
        shown += 1;
        try writer.raw(item_start);
        try writeLine(writer, kind_words, row, line, zone);
        try writer.raw(item_end);
    }
    if (count > shown) {
        try writer.raw(item_start);
        try writer.text(fits.print(&digits, "and {d} more", .{count - shown}));
        try writer.raw(item_end);
    }
    try writer.raw(details_end);
    assert(shown <= lines_shown_max);
    return true;
}

/// The person's stockpiles that are short, as their page counts them: one line, last.
fn writeShort(writer: *html.Writer, job: *const Job) html.render.Error!bool {
    assert(writer.context == .text);
    assert(job.done and job.failure == null);
    const short = job.head.piles_short;
    if (short == 0) return false;
    var digits: [40]u8 = undefined;
    try writer.raw(paragraph_start);
    try writer.raw(stockpiles_link);
    try writer.text("Stockpiles short");
    try writer.raw(anchor_end);
    try writer.text(fits.print(&digits, ": {d}", .{short}));
    try writer.text(if (short == 1) " stockpile" else " stockpiles");
    try writer.raw(paragraph_end);
    return true;
}

fn writeTitle(writer: *html.Writer, kind: Kind) html.render.Error!void {
    assert(writer.context == .text);
    const kind_words = &words[@backingInt(kind)];
    assert(kind_words.title.len > 0);
    switch (kind) {
        inline else => |known| try writer.raw(words[@backingInt(known)].link),
    }
    try writer.text(kind_words.title);
    try writer.raw(anchor_end);
}

/// "<name>: 3 jobs, since <time>": the name escaped, a count where the kind counts, and
/// its time where it has one.
fn writeLine(writer: *html.Writer, kind_words: *const Words, row: *const Row, line: Line, zone: ?*const tz.Zone) html.render.Error!void {
    assert(writer.context == .text);
    assert(line.count > 0);
    try writer.raw(name_start);
    try writer.text(row.who.nameSlice());
    try writer.raw(name_end);
    if (kind_words.one.len > 0) {
        var digits: [24]u8 = undefined;
        try writer.text(": ");
        try writer.text(fits.print(&digits, "{d}", .{line.count}));
        try writer.text(if (line.count == 1) kind_words.one else kind_words.many);
    } else try writer.text(kind_words.note);
    const at = line.at orelse return;
    var text: [32]u8 = undefined;
    // A kind that counts nothing has its time right after its note.
    if (kind_words.one.len > 0) {
        if (kind_words.at.len == 0) return;
        try writer.text(kind_words.at);
    } else if (kind_words.note.len == 0 or kind_words.note[kind_words.note.len - 1] != ' ') return;
    try writer.text(mine_page.timeText(&text, zone, at));
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const scopes = @import("../sso/scopes.zig");
const pl = @import("../users/planets.zig");

const test_now: i64 = 1_800_000_000;

/// A character with nothing to do: every part read a minute ago, a queue for three days,
/// every slot held.
fn testRow(row: *Row, id: u32, name: []const u8) void {
    assert(id > 0 and name.len > 0);
    const read: @import("../esi/character_parts.zig").Stored = .{ .read_at = test_now - 60, .expires_at = test_now + 60, .refused = false };
    row.* = .{
        .who = undefined,
        .queue_ends = test_now + 3 * soon_s,
        .queue_unfinished = 5,
        .queue_paused = false,
        .queue = read,
        .oldest = test_now - 60,
        .first_done = null,
        .plan_queued = 0,
        .ending = 0,
        .ending_first = null,
        .waiting = 0,
        .waiting_first = null,
        .reinforced = 0,
        .reinforced_first = null,
        .operations = 0,
        .operations_first = null,
        .colonies = false,
    };
    const who = &row.who;
    who.* = .{ .id = id, .name = undefined, .name_len = @intCast(name.len), .label = .{}, .scopes = scopes.known, .skills = read, .jobs = read, .levels = @splat(0), .held = @splat(0), .done = @splat(0) };
    @memcpy(who.name[0..name.len], name);
    for (slots.classes[0 .. slots.meters.len - 1], slots.meters[0 .. slots.meters.len - 1]) |class, meter| {
        who.held[@backingInt(class)] = slots.available(meter, &who.levels);
    }
    assert(row.who.nameSlice().len == name.len);
}

fn testJob(job: *Job, count: u32) void {
    assert(count <= today.who_max);
    job.init(1, test_now);
    job.done = true;
    job.count = count;
    job.head = .{ .skills_ticked = true, .jobs_ticked = true };
    job.planets.count = 0;
    var name: [32]u8 = undefined;
    for (job.rows[0..count], 0..) |*row, at| testRow(row, @intCast(at + 1), fits.print(&name, "Pilot {d}", .{at + 1}));
    assert(job.slice().len == count);
}

/// Makes `row` need `kind` and nothing else.
fn testNeed(job: *Job, row: *Row, kind: Kind) void {
    assert(row.who.id > 0);
    switch (kind) {
        .access_lost => row.who.scopes = null,
        .extractor_stopped, .storage_full => testColony(job, row.who.id, kind),
        .den_reinforced => {
            row.reinforced = 2;
            row.reinforced_first = test_now + 3600;
        },
        .queue_empty => {
            row.queue_unfinished = 0;
            row.queue_ends = null;
        },
        .queue_paused => {
            row.queue_paused = true;
            row.queue_ends = null;
        },
        .jobs_done => {
            row.who.done[0] = 1;
            row.first_done = test_now - 600;
        },
        .contract_waiting => {
            row.waiting = 1;
            row.waiting_first = test_now + 7200;
        },
        .contract_ending => {
            row.ending = 3;
            row.ending_first = test_now + 600;
        },
        .queue_ending => row.queue_ends = test_now + 3600,
        .den_operations => {
            row.operations = 1;
            row.operations_first = null;
        },
        .slots_free => row.who.held[0] = 0,
        .plan_unqueued => row.who.plan_left = 4,
    }
    assert(judge(job, row, kind) != null);
}

/// One colony of the character in `kind`'s state, read by the planets job.
fn testColony(job: *Job, id: u32, kind: Kind) void {
    assert(kind == .extractor_stopped or kind == .storage_full);
    assert(job.planets.count + 2 <= pl.lines_max);
    const base: pl.Line = .{
        .kind = .colony,
        .character_id = id,
        .planet_id = 40_000_000 + id,
        .planet_type = @fromBackingInt(0),
        .system_id = 30000142,
        .level = 4,
        .last_update = test_now - 3600,
        .first_end = test_now - 300,
        .pin_id = 0,
        .item = 0,
        .item_name = .{},
        .amount = 1,
        .cycle_s = 0,
        .at = null,
        .used_m3 = 0,
        .capacity_m3 = 0,
        .idle = 0,
    };
    job.planets.lines[job.planets.count] = base;
    var pin = base;
    pin.pin_id = 9;
    pin.item = 2268;
    if (kind == .extractor_stopped) {
        pin.kind = .extractor;
        pin.at = test_now - 300;
    } else {
        pin.kind = .storage;
        pin.used_m3 = 500;
        pin.capacity_m3 = 500;
    }
    job.planets.lines[job.planets.count + 1] = pin;
    job.planets.count += 2;
    job.planets_read = true;
}

fn testWrite(buffer: []u8, job: ?*const Job, setup: ?Setup) []const u8 {
    var writer: html.Writer = .init(buffer);
    const view: View = .{ .job = job, .setup = setup, .zone = null };
    write(&writer, &view) catch unreachable;
    return writer.written();
}

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

var test_job: Job = undefined;
var test_buffer: [size_max]u8 = undefined;

test "today list: every kind alone says what, who and when, links its page, and nothing else" {
    for (kinds) |kind| {
        testJob(&test_job, 2);
        test_job.planets.count = 0;
        test_job.planets_read = true;
        testNeed(&test_job, &test_job.rows[1], kind);
        for (kinds) |other| {
            const fired = judge(&test_job, &test_job.rows[0], other) != null or judge(&test_job, &test_job.rows[1], other) != null;
            try testing.expectEqual(other == kind, fired);
        }
        const text = testWrite(&test_buffer, &test_job, null);
        try testing.expect(has(text, words[@backingInt(kind)].title));
        try testing.expect(has(text, "<strong>Pilot 2</strong>"));
        try testing.expect(!has(text, "Pilot 1<"));
        try testing.expect(!has(text, "Nothing needs you"));
        try testing.expect(!has(text, "<details>"));
    }
    try testing.expect(has(testWrite(&test_buffer, &test_job, null), "<a href=\"/my-characters\">Training plan: none of it"));
}

test "today list: the words of each line" {
    testJob(&test_job, 1);
    testNeed(&test_job, &test_job.rows[0], .jobs_done);
    try testing.expect(has(testWrite(&test_buffer, &test_job, null), "<strong>Pilot 1</strong>: 1 job, since 2027-01-15 07:50"));
    testJob(&test_job, 1);
    testNeed(&test_job, &test_job.rows[0], .queue_ending);
    try testing.expect(has(testWrite(&test_buffer, &test_job, null), "<strong>Pilot 1</strong>: the last skill ends 2027-01-15 09:00"));
    testJob(&test_job, 1);
    testNeed(&test_job, &test_job.rows[0], .access_lost);
    try testing.expect(has(testWrite(&test_buffer, &test_job, null), "<strong>Pilot 1</strong>: no token is kept, so nothing of it is read; log in with it to grant access</p>"));
    testJob(&test_job, 1);
    testNeed(&test_job, &test_job.rows[0], .den_operations);
    try testing.expect(has(testWrite(&test_buffer, &test_job, null), "<strong>Pilot 1</strong>: 1 operation</p>"));
    testJob(&test_job, 1);
    testNeed(&test_job, &test_job.rows[0], .contract_ending);
    try testing.expect(has(testWrite(&test_buffer, &test_job, null), ": 3 contracts, the first until 2027-01-15 08:10"));
}

test "today list: every kind together, the most urgent first, folded with a count past one" {
    testJob(&test_job, today.who_max);
    for (test_job.rows[0..test_job.count], 0..) |*row, at| {
        // Each character needs one kind in turn, and every one a den reinforced too.
        testNeed(&test_job, row, kinds[at % kinds.len]);
        if (kinds[at % kinds.len] != .den_reinforced) testNeed(&test_job, row, .den_reinforced);
    }
    const text = testWrite(&test_buffer, &test_job, .{ .done = 2, .total = 6 });
    var last: usize = 0;
    for (kinds) |kind| {
        const at = std.mem.find(u8, text, words[@backingInt(kind)].title) orelse return error.TestUnexpectedResult;
        try testing.expect(at > last);
        last = at;
    }
    try testing.expect(std.mem.find(u8, text, "Setup</a>: 2 of 6 done").? > last);
    try testing.expect(has(text, "Dens reinforced</a>: 256 characters</summary>"));
    try testing.expect(has(text, "<li>and 236 more</li>"));
    try testing.expect(has(text, "No access</a>: 20 characters</summary>"));
    try testing.expect(has(text, "<li><strong>Pilot 14</strong>: no token is kept, so nothing of it is read; log in with it to grant access</li>"));
    try testing.expect(!has(text, "Nothing needs you"));
    try testing.expect(text.len <= size_max);
}

test "today list: a part not read, not granted or not ticked says nothing" {
    testJob(&test_job, 1);
    const row = &test_job.rows[0];
    row.queue_unfinished = 0;
    row.queue_ends = null;
    row.queue = .{ .read_at = null, .expires_at = 0, .refused = false };
    try testing.expect(judge(&test_job, row, .queue_empty) == null);
    row.queue = .{ .read_at = test_now - 60, .expires_at = test_now, .refused = true };
    try testing.expect(judge(&test_job, row, .queue_empty) == null);
    row.queue.refused = false;
    try testing.expect(judge(&test_job, row, .queue_empty) != null);
    test_job.head.skills_ticked = false;
    try testing.expect(judge(&test_job, row, .queue_empty) == null);
    test_job.head.skills_ticked = true;
    row.who.done[0] = 2;
    row.first_done = test_now;
    test_job.head.jobs_ticked = false;
    try testing.expect(judge(&test_job, row, .jobs_done) == null);
    test_job.head.jobs_ticked = true;
    row.who.jobs.read_at = null;
    try testing.expect(judge(&test_job, row, .jobs_done) == null);
    // Colonies never read say nothing, though the read found some.
    testColony(&test_job, row.who.id, .extractor_stopped);
    test_job.planets_read = false;
    try testing.expect(judge(&test_job, row, .extractor_stopped) == null);
}

test "today list: with nothing to do it says so, and when the oldest read was made" {
    testJob(&test_job, 3);
    test_job.rows[1].oldest = test_now - 7200;
    test_job.rows[2].oldest = null;
    const text = testWrite(&test_buffer, &test_job, null);
    try testing.expect(has(text, "Nothing needs you now. The oldest read behind this list was made 2027-01-15 06:00."));
    for (test_job.rows[0..3]) |*row| row.oldest = null;
    try testing.expect(has(testWrite(&test_buffer, &test_job, null), "Nothing needs you now. Nothing has been read from EVE yet."));
    // The setup line alone is something to do; a failed read says so instead.
    try testing.expect(!has(testWrite(&test_buffer, &test_job, .{ .done = 1, .total = 3 }), "Nothing needs you"));
    const failed = testWrite(&test_buffer, null, null);
    try testing.expect(has(failed, "couldn't be read") and !has(failed, "Nothing needs you"));
}

test "today list: stockpiles short are one line, last, one reading as one" {
    testJob(&test_job, 3);
    test_job.head.piles_short = 1;
    const one = testWrite(&test_buffer, &test_job, null);
    try testing.expect(has(one, "<p><a href=\"/stockpiles\">Stockpiles short</a>: 1 stockpile</p>"));
    try testing.expect(!has(one, "Nothing needs you"));
    test_job.head.piles_short = 3;
    try testing.expect(has(testWrite(&test_buffer, &test_job, null), "Stockpiles short</a>: 3 stockpiles</p>"));
    test_job.head.piles_short = 0;
    try testing.expect(!has(testWrite(&test_buffer, &test_job, null), "Stockpiles short"));
}

test "today list: names from EVE are escaped" {
    testJob(&test_job, 1);
    const row = &test_job.rows[0];
    const name = "<b>&\"x";
    @memcpy(row.who.name[0..name.len], name);
    row.who.name_len = name.len;
    testNeed(&test_job, row, .queue_empty);
    const text = testWrite(&test_buffer, &test_job, null);
    try testing.expect(has(text, "<strong>&lt;b&gt;&amp;&quot;x</strong>"));
    try testing.expect(!has(text, "<b>&"));
}
