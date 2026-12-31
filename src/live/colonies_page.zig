//! The planets page (roadmap core 75): the colonies of all a pilot's characters, written
//! from one job's lines (src/users/planets.zig).
//!
//!   `/planets` takes no question. Above the colonies: a link to the planners, how old the
//!   oldest shown read is, a line for each character whose colonies aren't shown with the
//!   reason in My characters' words, and how many characters are being read now. Then
//!   each colony, the one whose extractor stops first on top: its system and planet type,
//!   its character and command center level, and when EVE last worked it out (EVE does so
//!   only when its pilot opens it in the game, so the page says the colony is as of then;
//!   an extractor's end stays right without it). Then its extractors, with what they take
//!   out, how much a cycle and when they stop or stopped; what its storage and launchpads
//!   hold, with the m³ used of the type's capacity; and its factories, a line a schematic,
//!   with how many are idle.
//!
//!   Everything from EVE is escaped as any other text. A planet is named by its system and
//!   type: ESI's published spec has no route that names planets.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const scopes = @import("../sso/scopes.zig");
const parts = @import("../esi/character_parts.zig");
const pl = @import("../users/planets.zig");
const mine_page = @import("my_characters_page.zig");

const Job = pl.Job;
const Who = pl.Who;
const Line = pl.Line;
const Status = mine_page.Status;

pub const path = "/planets";
/// Bytes kept free after the colonies for the rest of the page.
const tail_reserve: u32 = 2 * 1024;

/// What the page knows besides the job's lines.
pub const View = struct {
    /// Unix seconds now.
    now: i64,
    /// Per character: a read job holds it, or it was asked for now.
    held: *const [pl.who_max]bool,
};

/// The character's status, in the order My characters checks its reasons, except that a
/// read shown is shown whatever came after it.
pub fn status(who: *const Who, held: bool, now: i64) Status {
    assert(who.id > 0);
    assert(who.name_len > 0);
    if (!who.ticked) return .not_ticked;
    if (who.shown_at) |at| return .{ .age = @max(now - at, 0) };
    const granted = who.scopes orelse return .needs_grant;
    if (!parts.wanted(.planets, true, granted & scopes.known)) return .needs_grant;
    if (who.stored.refused) return .refused;
    return if (held) .not_read_yet else .not_answering;
}

/// Whether opening the page asks for a read of the character now.
pub fn due(who: *const Who, now: i64) bool {
    assert(who.id > 0);
    const granted = (who.scopes orelse return false) & scopes.known;
    const result = parts.wanted(.planets, who.ticked, granted) and parts.due(.planets, who.stored, now);
    assert(!result or who.ticked);
    return result;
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
    \\<title>Planets - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Planets</h1>
    \\<p><a href="/planets/plan">The planners: what a chain takes, and what your planets can make</a></p>
    \\
);
const none_yet = html.markup("<p>No characters yet.</p>\n");
const oldest_start = html.markup("<p>The oldest read shown is from ");
const sentence_end = html.markup(".</p>\n");
const missing_start = html.markup("<p>");
const missing_middle = html.markup(": not shown, ");
const reading_start = html.markup("<p>Characters being read now: ");
const reading_end = html.markup(". <a href=\"/planets\">Look again</a> in a minute.</p>\n");
const no_colonies = html.markup("<p>No colonies to show.</p>\n");
const colony_start = html.markup("<h2>");
const colony_middle = html.markup("</h2>\n<p>");
const colony_end = html.markup(".</p>\n");
const list_start = html.markup("<ul>\n");
const item_start = html.markup("<li>");
const item_end = html.markup("</li>\n");
const list_end = html.markup("</ul>\n");
const cut_note = html.markup("<p>Some lines were left out: there are more than this page holds.</p>\n");
const body_end = html.markup("</body>\n</html>\n");
const too_long = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Planets - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Planets</h1>
    \\<p>This page has more to show than it can hold.</p>
    \\</body>
    \\</html>
    \\
);

fn failureText(failure: pl.Failure) []const u8 {
    return switch (failure) {
        .too_many => "it has more colonies, pins or stored kinds than are read",
        .failed => "the last read failed",
    };
}

/// A planet in words: its system, or the system's ID until the static data names it, and
/// its type.
fn writePlanet(writer: *html.Writer, line: *const Line) html.render.Error!void {
    assert(line.kind == .colony);
    assert(line.system_id > 0);
    var digits: [24]u8 = undefined;
    if (line.item_name.len > 0) {
        try writer.text(line.item_name.slice());
    } else try writer.text(fits.print(&digits, "System {d}", .{line.system_id}));
    try writer.text(", ");
    try writer.text(line.planet_type.label());
    try writer.text(" planet");
}

/// "in 3 h 20 min" or "2 h ago": a time to come or gone, from `now`.
pub fn whenText(out: *[48]u8, at: i64, now: i64) []const u8 {
    assert(now >= 0);
    const ahead = at > now;
    const span: u64 = @abs(at - now);
    const days = span / 86_400;
    const hours = (span % 86_400) / 3_600;
    const minutes = (span % 3_600) / 60;
    var buffer: [32]u8 = undefined;
    const length = if (days > 0)
        fits.print(&buffer, "{d} d {d} h", .{ days, @as(u5, @intCast(hours)) })
    else if (hours > 0)
        fits.print(&buffer, "{d} h {d} min", .{ @as(u5, @intCast(hours)), @as(u6, @intCast(minutes)) })
    else
        fits.print(&buffer, "{d} min", .{minutes});
    comptime assert("in ".len + buffer.len <= out.len and buffer.len + " ago".len <= out.len);
    const result = if (ahead)
        std.fmt.bufPrint(out, "in {s}", .{length}) catch unreachable
    else
        std.fmt.bufPrint(out, "{s} ago", .{length}) catch unreachable;
    assert(result.len > 0);
    return result;
}

// ---- The page ----------------------------------------------------------------------------

/// Renders the page from the ended job; a page whose head alone overflows is answered with
/// a short page that says so.
pub fn render(buffer: []u8, job: *const Job, view: *const View) []const u8 {
    assert(buffer.len >= too_long.trusted_bytes.len + tail_reserve);
    assert(job.done and job.failure == null);
    const written = write(buffer, job, view) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn write(buffer: []u8, job: *const Job, view: *const View) html.render.Error![]const u8 {
    assert(job.who_count <= pl.who_max and job.count <= pl.lines_max);
    assert(buffer.len > tail_reserve);
    var writer: html.Writer = .init(buffer);
    try writer.raw(page_head);
    if (job.who_count == 0) {
        try writer.raw(none_yet);
        try writer.raw(body_end);
        return writer.written();
    }
    try writeReads(&writer, job, view);
    if (job.count == 0) try writer.raw(no_colonies);
    var cut = job.cut;
    var at: u32 = 0;
    while (at < job.count) {
        assert(job.lines[at].kind == .colony);
        const end = colonyEnd(job, at);
        // A colony that would leave no room for the page's end isn't begun.
        if (writer.len + tail_reserve >= buffer.len) {
            cut = true;
            break;
        }
        try writeColony(&writer, job, job.lines[at..end], view.now);
        at = end;
    }
    if (cut) try writer.raw(cut_note);
    try writer.raw(body_end);
    return writer.written();
}

/// Where the colony whose own line is at `start` ends.
fn colonyEnd(job: *const Job, start: u32) u32 {
    assert(start < job.count);
    assert(job.lines[start].kind == .colony);
    var end = start + 1;
    while (end < job.count and job.lines[end].kind != .colony) : (end += 1) {}
    assert(end <= job.count);
    return end;
}

/// The oldest shown read's age, each character not shown and why, and how many are read.
fn writeReads(writer: *html.Writer, job: *const Job, view: *const View) html.render.Error!void {
    assert(job.who_count > 0);
    assert(writer.context == .text);
    var oldest: ?i64 = null;
    var reading: u32 = 0;
    var age: [32]u8 = undefined;
    for (job.who[0..job.who_count], view.held[0..job.who_count]) |*who, held| {
        if (held) reading += 1;
        const value = status(who, held, view.now);
        switch (value) {
            .age => |seconds| oldest = @max(oldest orelse 0, seconds),
            else => {
                try writer.raw(missing_start);
                try writer.text(who.nameSlice());
                try writer.raw(missing_middle);
                try writer.text(mine_page.reasonText(value));
                if (who.failure) |failure| {
                    try writer.text("; ");
                    try writer.text(failureText(failure));
                }
                try writer.raw(sentence_end);
            },
        }
    }
    if (oldest) |seconds| {
        try writer.raw(oldest_start);
        try writer.text(mine_page.ageText(&age, seconds));
        try writer.raw(sentence_end);
    }
    if (reading > 0) {
        var number: [40]u8 = undefined;
        try writer.raw(reading_start);
        try writer.text(mine_page.grouped(&number, reading));
        try writer.raw(reading_end);
    }
}

fn whoName(job: *const Job, id: u32) []const u8 {
    assert(id > 0);
    assert(job.who_count <= pl.who_max);
    for (job.who[0..job.who_count]) |*who| {
        if (who.id == id) return who.nameSlice();
    }
    // Every line's character was checked against the list as it was read.
    unreachable;
}

/// One colony: its heading and line, then its pins.
fn writeColony(writer: *html.Writer, job: *const Job, lines: []const Line, now: i64) html.render.Error!void {
    assert(lines.len >= 1 and lines[0].kind == .colony);
    const colony = &lines[0];
    assert(colony.item == 0 and colony.pin_id == 0);
    var digits: [48]u8 = undefined;
    try writer.raw(colony_start);
    try writePlanet(writer, colony);
    try writer.raw(colony_middle);
    try writer.text(whoName(job, colony.character_id));
    try writer.text(fits.print(&digits, ", command center level {d}. As of ", .{colony.level}));
    try writer.text(mine_page.ageText(digits[0..32], @max(now - colony.last_update, 0)));
    try writer.text(", when you last opened it in the game");
    try writer.raw(colony_end);
    if (lines.len == 1) return;
    try writer.raw(list_start);
    for (lines[1..]) |*line| {
        try writer.raw(item_start);
        try writeLine(writer, line, now);
        try writer.raw(item_end);
    }
    try writer.raw(list_end);
}

fn writeItemName(writer: *html.Writer, line: *const Line) html.render.Error!void {
    assert(line.kind != .colony);
    assert(line.item > 0);
    var digits: [24]u8 = undefined;
    if (line.item_name.len > 0) {
        try writer.text(line.item_name.slice());
    } else try writer.text(fits.print(&digits, "Type {d}", .{line.item}));
}

fn writeLine(writer: *html.Writer, line: *const Line, now: i64) html.render.Error!void {
    assert(line.kind != .colony);
    assert(writer.context == .text);
    var number: [40]u8 = undefined;
    var when: [48]u8 = undefined;
    switch (line.kind) {
        .colony => unreachable,
        .extractor => {
            try writer.text("Extractor: ");
            try writeItemName(writer, line);
            try writer.text(", ");
            try writer.text(mine_page.grouped(&number, line.amount));
            try writer.text(" a cycle of ");
            try writer.text(mine_page.grouped(&number, line.cycle_s / 60));
            try writer.text(" min; ");
            if (line.at) |at| {
                try writer.text(if (at > now) "stops " else "stopped ");
                try writer.text(whenText(&when, at, now));
            } else try writer.text("not running");
        },
        .storage => {
            try writeItemName(writer, line);
            try writer.text(": ");
            try writer.text(mine_page.grouped(&number, line.used_m3));
            try writer.text(" of ");
            try writer.text(mine_page.grouped(&number, line.capacity_m3));
            try writer.text(" m³ used");
        },
        .content => {
            try writer.text("Holds ");
            try writer.text(mine_page.grouped(&number, line.amount));
            try writer.text(" ");
            try writeItemName(writer, line);
        },
        .factories => {
            try writer.text("Making ");
            try writeItemName(writer, line);
            try writer.text(": ");
            try writer.text(mine_page.grouped(&number, line.amount));
            try writer.text(if (line.amount == 1) " factory" else " factories");
            if (line.idle > 0) {
                try writer.text(", ");
                try writer.text(mine_page.grouped(&number, line.idle));
                try writer.text(" idle");
            }
        },
    }
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn testWho(who: *Who, id: u32, name: []const u8, shown_at: ?i64) void {
    who.* = .{ .id = id, .name = undefined, .name_len = @intCast(name.len), .scopes = scopes.known, .ticked = true, .stored = .{}, .shown_at = shown_at, .failure = null };
    @memcpy(who.name[0..name.len], name);
}

fn testLine(line: *Line, kind: pl.Kind, item_name: []const u8) void {
    line.* = .{
        .kind = kind,
        .character_id = 7,
        .planet_id = 40000002,
        .planet_type = .plasma,
        .system_id = 30000142,
        .level = 4,
        .last_update = 1_800_000_000 - 7_200,
        .first_end = 1_800_000_000 + 3_600,
        .pin_id = if (kind == .colony) 0 else 1,
        .item = if (kind == .colony) 0 else 2268,
        .item_name = .{},
        .amount = 0,
        .cycle_s = 0,
        .at = null,
        .used_m3 = 0,
        .capacity_m3 = 0,
        .idle = 0,
    };
    const name = if (kind == .colony) "Jita" else item_name;
    @memcpy(line.item_name.bytes[0..name.len], name);
    line.item_name.len = @intCast(name.len);
}

test "planets page: a colony with its extractor, storage, contents and factories" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [64 * 1024]u8 = undefined;
        var held: [pl.who_max]bool = @splat(false);
    };
    const job = &static.job;
    job.init(3);
    job.done = true;
    testWho(&job.who[0], 7, "Ann <Pilot>", 1_800_000_000 - 600);
    testWho(&job.who[1], 8, "Bob", null);
    job.who[1].ticked = false;
    job.who_count = 2;
    testLine(&job.lines[0], .colony, "");
    testLine(&job.lines[1], .extractor, "Base Metals");
    job.lines[1].amount = 7012;
    job.lines[1].cycle_s = 1800;
    job.lines[1].at = 1_800_000_000 + 3_600 + 1_200;
    testLine(&job.lines[2], .storage, "Storage Facility");
    job.lines[2].used_m3 = 1234;
    job.lines[2].capacity_m3 = 12000;
    testLine(&job.lines[3], .content, "Base Metals");
    job.lines[3].amount = 3000;
    testLine(&job.lines[4], .factories, "Reactive Metals");
    job.lines[4].amount = 3;
    job.lines[4].idle = 1;
    job.count = 5;
    const view: View = .{ .now = 1_800_000_000, .held = &static.held };
    const page = render(&static.buffer, job, &view);
    const has = struct {
        fn f(text: []const u8, part: []const u8) bool {
            return std.mem.find(u8, text, part) != null;
        }
    }.f;
    try testing.expect(has(page, "<h2>Jita, Plasma planet</h2>\n<p>Ann &lt;Pilot&gt;, command center level 4. As of 2 h ago, when you last opened it in the game.</p>"));
    try testing.expect(has(page, "<li>Extractor: Base Metals, 7,012 a cycle of 30 min; stops in 1 h 20 min</li>"));
    try testing.expect(has(page, "<li>Storage Facility: 1,234 of 12,000 m³ used</li>\n<li>Holds 3,000 Base Metals</li>"));
    try testing.expect(has(page, "<li>Making Reactive Metals: 3 factories, 1 idle</li>"));
    try testing.expect(has(page, "<p>Bob: not shown, not ticked.</p>"));
    try testing.expect(has(page, "<p>The oldest read shown is from 10 min ago.</p>"));
    try testing.expect(has(page, "<a href=\"/planets/plan\">"));
    try testing.expect(!has(page, "left out"));
    // A stopped extractor, and lines left out.
    job.lines[1].at = 1_800_000_000 - 90 * 60;
    job.cut = true;
    const again = render(&static.buffer, job, &view);
    try testing.expect(has(again, "stopped 1 h 30 min ago"));
    try testing.expect(has(again, "Some lines were left out"));
}

test "planets page: no characters, no colonies, and a page too small" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [16 * 1024]u8 = undefined;
        var held: [pl.who_max]bool = @splat(false);
    };
    const job = &static.job;
    job.init(3);
    job.done = true;
    const view: View = .{ .now = 1_800_000_000, .held = &static.held };
    try testing.expect(std.mem.find(u8, render(&static.buffer, job, &view), "No characters yet.") != null);
    testWho(&job.who[0], 7, "Ann", null);
    job.who_count = 1;
    static.held[0] = true;
    const page = render(&static.buffer, job, &view);
    try testing.expect(std.mem.find(u8, page, "No colonies to show.") != null);
    try testing.expect(std.mem.find(u8, page, "Characters being read now: 1.") != null);
    try testing.expect(std.mem.find(u8, page, "Ann: not shown, not read yet.") != null);
    static.held[0] = false;
}

test "planets page: times to come and gone" {
    var out: [48]u8 = undefined;
    try testing.expectEqualStrings("in 5 min", whenText(&out, 1300, 1000));
    try testing.expectEqualStrings("2 h 0 min ago", whenText(&out, 1000, 8200));
    try testing.expectEqualStrings("in 1 d 1 h", whenText(&out, 90_000, 0));
}

test "colonies: the longest span fits" {
    var out: [48]u8 = undefined;
    try testing.expectEqualStrings("in 5 h 7 min", whenText(&out, 3_600 * 5 + 7 * 60, 0));
    const far = whenText(&out, 0, std.math.maxInt(i64));
    try testing.expectEqualStrings("106751991167300 d 15 h ago", far);
}
