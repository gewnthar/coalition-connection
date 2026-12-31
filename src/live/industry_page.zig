//! The industry overview (roadmap core 86): every character of a pilot at once, with who
//! has room and who should train, written from one job (src/users/industry.zig).
//!
//!   `/industry` takes no question. On top: the totals of the four meters, how many
//!   colonies need a restart, and what the page can't count. Then one row per character,
//!   grouped by label as in My characters, each a details element that opens without a
//!   script. Its summary holds four short meters, Manufacturing, Science, Reactions and
//!   Planets, each as used of available, with jobs done but not delivered and the skill
//!   level that would add the next slot; a part not ticked, not granted or not read yet
//!   says why in My characters' words, never as 0. Inside: the character's jobs by kind,
//!   the soonest end first, in the pilot's timezone, then its colonies, each in one line
//!   with its state as /planets judges it (src/users/colony_state.zig).
//!
//!   More jobs than slots is shown as it is: skills and jobs are read at different times.
//!   Everything from EVE is escaped as any other text.

const std = @import("std");
const assert = std.debug.assert;
const fits = @import("../fits.zig");
const html = @import("../html/root.zig");
const scopes = @import("../sso/scopes.zig");
const tz = @import("../tz/root.zig");
const parts = @import("../esi/character_parts.zig");
const industry_jobs = @import("../esi/industry_jobs.zig");
const slots = @import("../industry/slots.zig");
const by_hand = @import("../industry/by_hand.zig");
const training_page = @import("training_page.zig");
const ind = @import("../users/industry.zig");
const pl = @import("../users/planets.zig");
const colony_state = @import("../users/colony_state.zig");
const mine_page = @import("my_characters_page.zig");
const colonies_page = @import("colonies_page.zig");

const Job = ind.Job;
const Who = ind.Who;
const Status = mine_page.Status;
const Meter = slots.Meter;
const meters_count = slots.meters.len;

pub const path = "/industry";
/// Bytes kept free after the characters for the rest of the page.
const tail_reserve: u32 = 2 * 1024;

/// What the page knows besides the job's rows.
pub const View = struct {
    /// Unix seconds now.
    now: i64,
    /// Per character: a read job holds it, or it was asked for now.
    held: *const [ind.who_max]bool,
};

/// A part's status for a character, in the order My characters checks its reasons.
/// A part's status for a character, in My characters' order of reasons: the skills, the
/// jobs, or (for the today list) the skill queue, all read with the same token.
pub fn partStatus(who: *const Who, part: parts.Part, ticked: bool, stored: parts.Stored, held: bool, now: i64) Status {
    assert(who.id > 0);
    assert(part == .skills or part == .industry_jobs or part == .skillqueue);
    if (!ticked) return .not_ticked;
    const granted = who.scopes orelse return .needs_grant;
    if (!parts.wanted(part, true, granted & scopes.known)) return .needs_grant;
    if (stored.refused) return .refused;
    if (stored.read_at) |at| return .{ .age = @max(now - at, 0) };
    return if (held) .not_read_yet else .not_answering;
}

pub fn skillsStatus(job: *const Job, who: *const Who, held: bool, now: i64) Status {
    assert(job.done and job.failure == null);
    return partStatus(who, .skills, job.skills_ticked, who.skills, held, now);
}

pub fn jobsStatus(job: *const Job, who: *const Who, held: bool, now: i64) Status {
    assert(job.done and job.failure == null);
    return partStatus(who, .industry_jobs, job.jobs_ticked, who.jobs, held, now);
}

/// The planets job's row of the character, or null when it came after that job's list.
pub fn planetsWho(job: *const Job, id: u32) ?*const pl.Who {
    assert(id > 0);
    assert(job.planets.who_count <= pl.who_max);
    for (job.planets.who[0..job.planets.who_count]) |*who| {
        if (who.id == id) return who;
    }
    return null;
}

pub fn planetsStatus(job: *const Job, who: *const Who, held: bool, now: i64) Status {
    assert(job.done and job.failure == null);
    const planets_who = planetsWho(job, who.id) orelse return .not_read_yet;
    return colonies_page.status(planets_who, held, now);
}

/// Whether opening the page asks for a read of the character now: its skills, its jobs or
/// its colonies are due.
pub fn due(job: *const Job, who: *const Who, now: i64) bool {
    assert(who.id > 0);
    const granted = (who.scopes orelse return false) & scopes.known;
    const skills = parts.wanted(.skills, job.skills_ticked, granted) and parts.due(.skills, who.skills, now);
    const jobs = parts.wanted(.industry_jobs, job.jobs_ticked, granted) and parts.due(.industry_jobs, who.jobs, now);
    const planets = if (planetsWho(job, who.id)) |planets_who| colonies_page.due(planets_who, now) else false;
    const result = skills or jobs or planets;
    assert(!result or who.scopes != null);
    return result;
}

/// One character's four meters, each as used of available; null where a part is missing.
pub const Row = struct {
    used: [meters_count]?u32,
    available: [meters_count]?u8,
    done: [meters_count]u16,
    /// Colonies whose extractors need a restart.
    restart: u32,
    skills: Status,
    jobs: Status,
    planets: Status,
};

/// Works out a character's meters from the job.
pub fn rowOf(job: *const Job, who: *const Who, held: bool, now: i64) Row {
    assert(job.done and job.failure == null);
    assert(who.id > 0);
    var row: Row = .{
        .used = @splat(null),
        .available = @splat(null),
        .done = @splat(0),
        .restart = 0,
        .skills = skillsStatus(job, who, held, now),
        .jobs = jobsStatus(job, who, held, now),
        .planets = planetsStatus(job, who, held, now),
    };
    if (row.skills == .age) {
        for (slots.meters, &row.available) |meter, *available| available.* = slots.available(meter, &who.levels);
    }
    if (row.jobs == .age) {
        for (slots.classes[0 .. meters_count - 1], 0..) |class, at| {
            row.used[at] = who.held[@backingInt(class)];
            row.done[at] = who.done[@backingInt(class)];
        }
    }
    if (row.planets == .age) {
        var colonies: u32 = 0;
        const lines = job.planets.lines[0..job.planets.count];
        for (lines, 0..) |*line, at| {
            if (line.kind != .colony or line.character_id != who.id) continue;
            colonies += 1;
            if (colony_state.judge(lines[at..colony_state.colonyEnd(lines, at)], now).needsRestart()) row.restart += 1;
        }
        row.used[@backingInt(Meter.planets)] = colonies;
    }
    assert(row.restart <= pl.lines_max);
    return row;
}

// ---- Words -------------------------------------------------------------------------------

const page_head = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Industry - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Industry</h1>
    \\
);
const notes = html.markup(
    \\<p>Jobs run for a corporation use the same slots, but they aren't counted here: reading them needs an in-game role, which comes with 0.3.</p>
    \\<p>A colony's storage and factories are as of the last time you opened it in the game; its extractors' ends are as of the last read, which needs no visit.</p>
    \\
);
const none_yet = html.markup("<p>No characters yet.</p>\n");
const totals_start = html.markup("<p><strong>All characters</strong> whose parts are read: ");
const restart_start = html.markup("<p>Colonies that need a restart: ");
const sentence_end = html.markup(".</p>\n");
const jobs_cut = html.markup("<p>Some jobs were left out of the lists: there are more than this page holds. Every job is counted in the meters.</p>\n");
const colonies_cut = html.markup("<p>Some colonies were left out: there are more than this page holds.</p>\n");
const group_start = html.markup("<h2>");
const group_end = html.markup("</h2>\n");
const row_start = html.markup("<details>\n<summary><strong>");
const row_name_end = html.markup("</strong>");
const meter_break = html.markup("<br>\n");
const meter_open = html.markup(" <meter min=\"0\"");
const meter_close = html.markup("></meter> ");
const summary_end = html.markup("</summary>\n");
const row_end = html.markup("</details>\n");
const heading_start = html.markup("<p><strong>");
const heading_end = html.markup("</strong></p>\n");
const list_start = html.markup("<ul>\n");
const item_start = html.markup("<li>");
const item_end = html.markup("</li>\n");
const list_end = html.markup("</ul>\n");
const paragraph_start = html.markup("<p>");
const paragraph_end = html.markup("</p>\n");
const body_end = html.markup("</body>\n</html>\n");
const too_long = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Industry - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Industry</h1>
    \\<p>This page has more to show than it can hold.</p>
    \\</body>
    \\</html>
    \\
);

/// What a meter's used count is made of, for the words of a missing part.
fn usedWord(meter: Meter) []const u8 {
    return if (meter == .planets) "colonies " else "jobs ";
}

// ---- The page ----------------------------------------------------------------------------

/// Renders the page from the ended job; a page that would overflow is answered with a short
/// page that says so.
pub fn render(buffer: []u8, job: *const Job, view: *const View) []const u8 {
    assert(buffer.len >= too_long.trusted_bytes.len + tail_reserve);
    assert(job.done and job.failure == null);
    var zone: tz.Zone = undefined;
    const zoned = job.timezone.len > 0 and (if (tz.load(job.timezone.slice(), &zone)) |_| true else |_| false);
    const written = write(buffer, job, view, if (zoned) &zone else null) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn write(buffer: []u8, job: *const Job, view: *const View, zone: ?*const tz.Zone) html.render.Error![]const u8 {
    assert(job.who_count <= ind.who_max and job.count <= ind.jobs_max);
    assert(buffer.len > tail_reserve);
    var writer: html.Writer = .init(buffer);
    try writer.raw(page_head);
    if (job.who_count == 0) {
        try writer.raw(none_yet);
        try writer.raw(body_end);
        return writer.written();
    }
    try writeTotals(&writer, job, view);
    try writer.raw(notes);
    if (job.cut) try writer.raw(jobs_cut);
    if (job.planets.cut) try writer.raw(colonies_cut);
    for (job.who[0..job.who_count], view.held[0..job.who_count], 0..) |*who, held, at| {
        if (at == 0 or !std.mem.eql(u8, job.who[at - 1].label.slice(), who.label.slice())) {
            try writer.raw(group_start);
            try writer.text(if (who.label.len == 0) "No label" else who.label.slice());
            try writer.raw(group_end);
        }
        // A row that would leave no room for the page's end makes the page too long.
        if (writer.len + tail_reserve >= buffer.len) return error.BufferFull;
        try writeRow(&writer, job, who, rowOf(job, who, held, view.now), view.now, zone);
    }
    try writer.raw(body_end);
    return writer.written();
}

/// The four meters summed over the characters whose two parts are read, and the colonies
/// that need a restart.
fn writeTotals(writer: *html.Writer, job: *const Job, view: *const View) html.render.Error!void {
    assert(job.who_count > 0);
    assert(writer.context == .text);
    var used: [meters_count]u32 = @splat(0);
    var available: [meters_count]u32 = @splat(0);
    var counted: [meters_count]bool = @splat(false);
    var restart: u32 = 0;
    for (job.who[0..job.who_count], view.held[0..job.who_count]) |*who, held| {
        const row = rowOf(job, who, held, view.now);
        restart += row.restart;
        for (row.used, row.available, 0..) |count, room, at| {
            if (count == null or room == null) continue;
            used[at] += count.?;
            available[at] += room.?;
            counted[at] = true;
        }
    }
    var number: [40]u8 = undefined;
    try writer.raw(totals_start);
    for (slots.meters, 0..) |meter, at| {
        if (at > 0) try writer.text(", ");
        try writer.text(meter.label());
        // A meter no character has both parts of says so, never 0.
        if (!counted[at]) {
            try writer.text(": none read");
            continue;
        }
        try writer.text(" ");
        try writer.text(mine_page.grouped(&number, used[at]));
        try writer.text(" of ");
        try writer.text(mine_page.grouped(&number, available[at]));
    }
    try writer.raw(sentence_end);
    if (!counted[@backingInt(Meter.planets)]) return;
    try writer.raw(restart_start);
    try writer.text(mine_page.grouped(&number, restart));
    try writer.raw(sentence_end);
}

/// One character: its summary with the meters, then its jobs and colonies.
fn writeRow(writer: *html.Writer, job: *const Job, who: *const Who, row: Row, now: i64, zone: ?*const tz.Zone) html.render.Error!void {
    assert(who.id > 0);
    assert(writer.context == .text);
    try writer.raw(row_start);
    try writer.text(who.nameSlice());
    try writer.raw(row_name_end);
    for (slots.meters, 0..) |meter, at| {
        try writer.raw(meter_break);
        try writeMeter(writer, who, row, meter);
        assert(at < meters_count);
    }
    const unknown = who.held[@backingInt(slots.Class.unknown)];
    if (row.used[0] != null and unknown > 0) {
        var number: [40]u8 = undefined;
        try writer.raw(meter_break);
        try writer.text(mine_page.grouped(&number, unknown));
        try writer.text(" more of an activity this page does not know");
    }
    try writer.raw(summary_end);
    try writePlan(writer, who, row);
    try writeJobs(writer, job, who, row, zone);
    try writeColonies(writer, job, who, now);
    try writer.raw(row_end);
}

/// The character's training plan in short, and a button for each slot or planet skill
/// that would add one next, when its skills were read (roadmap core 88).
fn writePlan(writer: *html.Writer, who: *const Who, row: Row) html.render.Error!void {
    assert(who.id > 0);
    assert(writer.context == .text);
    var nexts: [slots.meters.len]training_page.SlotSkill = undefined;
    var count: u32 = 0;
    for (slots.meters, 0..) |meter, at| {
        if (row.available[at] == null) continue;
        const next = slots.next(meter, &who.levels) orelse continue;
        const skill = by_hand.slot_skills[next.skill];
        nexts[count] = .{ .skill = skill.id, .level = next.level, .name = skill.name };
        count += 1;
    }
    try training_page.writePlanLine(writer, who.id, who.plan_left, nexts[0..count]);
}

/// One meter: used of available, with a meter element, the jobs done and the next skill
/// level; or why a part is missing.
fn writeMeter(writer: *html.Writer, who: *const Who, row: Row, meter: Meter) html.render.Error!void {
    assert(writer.context == .text);
    const at = @backingInt(meter);
    assert(at < meters_count);
    try writer.text(meter.label());
    if (row.used[at] == null or row.available[at] == null) {
        try writer.text(": ");
        if (row.available[at] == null) {
            try writer.text("skills ");
            try writer.text(mine_page.reasonText(row.skills));
        }
        if (row.available[at] == null and row.used[at] == null) try writer.text("; ");
        if (row.used[at] == null) {
            try writer.text(usedWord(meter));
            try writer.text(mine_page.reasonText(if (meter == .planets) row.planets else row.jobs));
        }
        return;
    }
    var number: [40]u8 = undefined;
    try writer.raw(meter_open);
    try writer.attribute("max", fits.print(&number, "{d}", .{row.available[at].?}));
    try writer.attribute("value", fits.print(&number, "{d}", .{@min(row.used[at].?, row.available[at].?)}));
    try writer.raw(meter_close);
    try writer.text(mine_page.grouped(&number, row.used[at].?));
    try writer.text(" of ");
    try writer.text(mine_page.grouped(&number, row.available[at].?));
    if (row.done[at] > 0) {
        try writer.text(", ");
        try writer.text(mine_page.grouped(&number, row.done[at]));
        try writer.text(" done, not delivered");
    }
    if (meter == .planets and row.restart > 0) {
        try writer.text(", ");
        try writer.text(mine_page.grouped(&number, row.restart));
        try writer.text(" to restart");
    }
    if (slots.next(meter, &who.levels)) |next| {
        try writer.text(", next: ");
        try writer.text(by_hand.slot_skills[next.skill].name);
        try writer.text(fits.print(&number, " {d}", .{next.level}));
    }
}

/// The character's jobs by kind, the soonest end first, or why they are missing.
fn writeJobs(writer: *html.Writer, job: *const Job, who: *const Who, row: Row, zone: ?*const tz.Zone) html.render.Error!void {
    assert(writer.context == .text);
    assert(job.count <= ind.jobs_max);
    if (row.used[0] == null) return; // The summary says why.
    const headings = [_][]const u8{ "Manufacturing", "Science", "Reactions", "Other activities" };
    var any = false;
    for (slots.classes, headings) |class, heading| {
        var opened = false;
        for (job.lines[0..job.count]) |*line| {
            if (line.character_id != who.id or slots.classOf(line.activity) != class) continue;
            if (!opened) {
                try writer.raw(heading_start);
                try writer.text(heading);
                try writer.raw(heading_end);
                try writer.raw(list_start);
                opened = true;
            }
            try writer.raw(item_start);
            try writeJob(writer, line, class, job.now, zone);
            try writer.raw(item_end);
        }
        if (opened) try writer.raw(list_end);
        any = any or opened;
    }
    if (!any) {
        try writer.raw(paragraph_start);
        try writer.text("No jobs listed.");
        try writer.raw(paragraph_end);
    }
}

/// One job: its activity where its kind has several, what it makes, its runs and its end.
fn writeJob(writer: *html.Writer, line: *const ind.Line, class: slots.Class, now: i64, zone: ?*const tz.Zone) html.render.Error!void {
    assert(line.runs > 0);
    assert(class == slots.classOf(line.activity));
    var text: [40]u8 = undefined;
    if (class == .science) {
        const label = industry_jobs.activityLabel(line.activity);
        try writer.text(&.{std.ascii.toUpper(label[0])});
        try writer.text(label[1..]);
        try writer.text(": ");
    }
    if (class == .unknown) {
        try writer.text(fits.print(&text, "Activity {d}: ", .{line.activity}));
    }
    if (line.item_name.len > 0) {
        try writer.text(line.item_name.slice());
    } else try writer.text(fits.print(&text, "Type {d}", .{line.item}));
    try writer.text(fits.print(&text, ", {d} runs, ", .{line.runs}));
    var time: [32]u8 = undefined;
    if (ind.isDone(line, now)) {
        try writer.text("ended ");
        try writer.text(mine_page.timeText(&time, zone, line.ends));
        try writer.text(", done, not delivered");
    } else {
        try writer.text("ends ");
        try writer.text(mine_page.timeText(&time, zone, line.ends));
        if (line.status == .paused) try writer.text(", paused");
    }
}

/// The character's colonies, one line each with its state, or nothing when the summary
/// says why they are missing.
fn writeColonies(writer: *html.Writer, job: *const Job, who: *const Who, now: i64) html.render.Error!void {
    assert(writer.context == .text);
    assert(job.planets.count <= pl.lines_max);
    const lines = job.planets.lines[0..job.planets.count];
    var opened = false;
    for (lines, 0..) |*line, at| {
        if (line.kind != .colony or line.character_id != who.id) continue;
        if (!opened) {
            try writer.raw(heading_start);
            try writer.text("Colonies");
            try writer.raw(heading_end);
            try writer.raw(list_start);
            opened = true;
        }
        const colony = lines[at..colony_state.colonyEnd(lines, at)];
        try writer.raw(item_start);
        try colonies_page.writePlanet(writer, line);
        try writeNames(writer, colony, .extractor, ": takes out ");
        try writeNames(writer, colony, .factories, "; makes ");
        try writer.text("; ");
        try writer.text(colony_state.judge(colony, now).text());
        try writer.raw(item_end);
    }
    if (opened) try writer.raw(list_end);
}

/// The names of a colony's lines of `kind`, after `lead`; nothing when it has none.
fn writeNames(writer: *html.Writer, colony: []const pl.Line, kind: pl.Kind, lead: []const u8) html.render.Error!void {
    assert(colony.len > 0 and colony[0].kind == .colony);
    assert(kind == .extractor or kind == .factories);
    var count: u32 = 0;
    for (colony[1..]) |*line| {
        if (line.kind != kind) continue;
        try writer.text(if (count == 0) lead else ", ");
        try colonies_page.writeItemName(writer, line);
        count += 1;
    }
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

fn testWho(who: *Who, id: u32, name: []const u8, read_at: ?i64) void {
    who.* = .{
        .id = id,
        .name = undefined,
        .name_len = @intCast(name.len),
        .label = .{},
        .scopes = scopes.known,
        .skills = .{ .read_at = read_at, .expires_at = if (read_at) |at| at + 600 else 0 },
        .jobs = .{ .read_at = read_at, .expires_at = if (read_at) |at| at + 600 else 0 },
        .levels = @splat(0),
        .held = @splat(0),
        .done = @splat(0),
    };
    @memcpy(who.name[0..name.len], name);
}

fn testJob(job: *Job) void {
    job.init(3, 1_800_000_000);
    job.done = true;
    job.skills_ticked = true;
    job.jobs_ticked = true;
    job.planets.init(3);
    job.planets.done = true;
}

fn testLine(line: *ind.Line, id: u32, activity: u16, status: industry_jobs.Status, name: []const u8, ends: i64) void {
    line.* = .{ .character_id = id, .activity = activity, .status = status, .item = 587, .item_name = .{}, .runs = 10, .ends = ends };
    @memcpy(line.item_name.bytes[0..name.len], name);
    line.item_name.len = @intCast(name.len);
}

test "industry page: meters as used of available, jobs done, the next skill, and the jobs by kind" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [64 * 1024]u8 = undefined;
        var held: [ind.who_max]bool = @splat(false);
    };
    const job = &static.job;
    const now: i64 = 1_800_000_000;
    testJob(job);
    testWho(&job.who[0], 7, "Ann <Pilot>", now - 600);
    job.who[0].levels = .{ 5, 3, 4, 0, 0, 0, 1 };
    job.who[0].held = .{ 12, 1, 0, 1 };
    job.who[0].done = .{ 1, 0, 0, 0 };
    job.who_count = 1;
    testLine(&job.lines[0], 7, 1, .ready, "Rifter", now - 60);
    testLine(&job.lines[1], 7, 8, .active, "", now + 3_600);
    testLine(&job.lines[2], 7, 42, .paused, "Odd", now + 7_200);
    // A paused job past its old end isn't done: its end moves while it waits.
    testLine(&job.lines[3], 7, 9, .paused, "Fullerides", now - 7_200);
    job.count = 4;
    const view: View = .{ .now = now, .held = &static.held };
    const page = render(&static.buffer, job, &view);
    // More jobs than slots stands as it is; the meter element stops at its maximum.
    try testing.expect(has(page, "Manufacturing <meter min=\"0\" max=\"9\" value=\"9\"></meter> 12 of 9, 1 done, not delivered, next: Advanced Mass Production 4"));
    try testing.expect(has(page, "Science <meter min=\"0\" max=\"5\" value=\"1\"></meter> 1 of 5, next: Laboratory Operation 5"));
    try testing.expect(has(page, "Reactions <meter min=\"0\" max=\"1\" value=\"0\"></meter> 0 of 1, next: Mass Reactions 1"));
    try testing.expect(has(page, "1 more of an activity this page does not know"));
    try testing.expect(has(page, "<li>Rifter, 10 runs, ended 2027-01-15 07:59, done, not delivered</li>"));
    try testing.expect(has(page, "<li>Invention: Type 587, 10 runs, ends 2027-01-15 09:00</li>"));
    try testing.expect(has(page, "<p><strong>Other activities</strong></p>\n<ul>\n<li>Activity 42: Odd, 10 runs, ends 2027-01-15 10:00, paused</li>"));
    try testing.expect(has(page, "<li>Fullerides, 10 runs, ends 2027-01-15 06:00, paused</li>"));
    try testing.expect(has(page, "<summary><strong>Ann &lt;Pilot&gt;</strong>"));
    try testing.expect(has(page, "<h2>No label</h2>"));
    try testing.expect(has(page, "Manufacturing 12 of 9, Science 1 of 5, Reactions 0 of 1"));
    // Planets aren't shown: the planets job has no row for the character yet.
    try testing.expect(has(page, "Planets: colonies not read yet"));
    try testing.expect(has(page, "Reactions 0 of 1, Planets: none read."));
    try testing.expect(!has(page, "left out"));
}

test "industry page: a part not ticked, not granted or not read says why, never 0" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [64 * 1024]u8 = undefined;
        var held: [ind.who_max]bool = @splat(false);
    };
    const job = &static.job;
    const now: i64 = 1_800_000_000;
    testJob(job);
    job.jobs_ticked = false;
    testWho(&job.who[0], 7, "Ann", null);
    testWho(&job.who[1], 8, "Bob", now);
    job.who[1].scopes = 0;
    job.who[1].label = try @import("../users/label.zig").parse("Alts");
    job.who_count = 2;
    static.held[0] = true;
    const view: View = .{ .now = now, .held = &static.held };
    const page = render(&static.buffer, job, &view);
    try testing.expect(has(page, "Manufacturing: skills not read yet; jobs not ticked"));
    try testing.expect(has(page, "Manufacturing: skills needs a grant; jobs not ticked"));
    try testing.expect(has(page, "<h2>Alts</h2>"));
    try testing.expect(!has(page, "0 of"));
    try testing.expect(!has(page, "restart"));
    try testing.expect(!has(page, "<meter"));
}

test "industry page: colonies with their state, the restarts counted, and lines left out" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [64 * 1024]u8 = undefined;
        var held: [ind.who_max]bool = @splat(false);
    };
    const job = &static.job;
    const now: i64 = 1_800_000_000;
    testJob(job);
    testWho(&job.who[0], 7, "Ann", now - 600);
    job.who[0].levels[6] = 2;
    job.who_count = 1;
    const pw = &job.planets.who[0];
    pw.* = .{ .id = 7, .name = undefined, .name_len = 3, .scopes = scopes.known, .ticked = true, .stored = .{ .read_at = now - 60, .expires_at = now }, .shown_at = now - 60, .failure = null };
    job.planets.who_count = 1;
    const lines = &job.planets.lines;
    for (lines[0..3], [_]pl.Kind{ .colony, .extractor, .factories }) |*line, kind| {
        line.* = .{ .kind = kind, .character_id = 7, .planet_id = 40000002, .planet_type = @fromBackingInt(0), .system_id = 30000142, .level = 4, .last_update = now - 7_200, .first_end = now - 60, .pin_id = if (kind == .colony) 0 else 1, .item = if (kind == .colony) 0 else 2268, .item_name = .{}, .amount = 1, .cycle_s = 1800, .at = now - 60, .used_m3 = 0, .capacity_m3 = 0, .idle = 0 };
    }
    job.planets.count = 3;
    job.cut = true;
    const view: View = .{ .now = now, .held = &static.held };
    const page = render(&static.buffer, job, &view);
    try testing.expect(has(page, "Planets <meter min=\"0\" max=\"3\" value=\"1\"></meter> 1 of 3, 1 to restart, next: Interplanetary Consolidation 3"));
    try testing.expect(has(page, ": takes out Type 2268; makes Type 2268; extractor stopped</li>"));
    try testing.expect(has(page, "<p>Colonies that need a restart: 1.</p>"));
    try testing.expect(has(page, "Some jobs were left out"));
    try testing.expect(has(page, "No jobs listed."));
}

test "industry page: no characters, and a page too small" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [8 * 1024]u8 = undefined;
        var held: [ind.who_max]bool = @splat(false);
    };
    const job = &static.job;
    testJob(job);
    const view: View = .{ .now = 1_800_000_000, .held = &static.held };
    try testing.expect(has(render(&static.buffer, job, &view), "No characters yet."));
    for (job.who[0..40], 0..) |*who, at| testWho(who, @intCast(at + 1), "A pilot with a name", 1_800_000_000);
    job.who_count = 40;
    try testing.expect(has(render(&static.buffer, job, &view), "more to show than it can hold"));
}
