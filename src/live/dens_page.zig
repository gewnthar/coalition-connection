//! The mercenary dens page (roadmap core 77): the dens of all a pilot's characters, written
//! from one job's lines (src/users/dens.zig).
//!
//!   `/dens` takes no question. Above the dens: when the last whole read was, for the
//!   oldest character shown; a line for each character whose dens aren't shown with the
//!   reason in My characters' words, and why its last read stopped when one did; and how
//!   many characters are being read now. Then each den, by character: its planet and type,
//!   its state, infomorphs, both evolution levels and amounts, and when a reinforcement
//!   ends; then each operation it offers that hasn't ended, with its state and when it
//!   expires. A word ESI's spec doesn't name shows as "unknown".
//!
//!   Everything from EVE is escaped as any other text. A planet is named by its ID: ESI's
//!   published spec has no route that names planets.

const std = @import("std");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const scopes = @import("../sso/scopes.zig");
const parts = @import("../esi/character_parts.zig");
const dens = @import("../esi/dens.zig");
const dn = @import("../users/dens.zig");
const mine_page = @import("my_characters_page.zig");
const colonies_page = @import("colonies_page.zig");

const Job = dn.Job;
const Who = dn.Who;
const Line = dn.Line;
const Status = mine_page.Status;

pub const path = "/dens";
/// Bytes kept free after the dens for the rest of the page.
const tail_reserve: u32 = 2 * 1024;

/// What the page knows besides the job's lines.
pub const View = struct {
    /// Unix seconds now.
    now: i64,
    /// Per character: a read job holds it, or it was asked for now.
    held: *const [dn.who_max]bool,
};

/// The character's status, as the planets page tells it.
pub fn status(who: *const Who, held: bool, now: i64) Status {
    assert(who.id > 0);
    assert(who.name_len > 0);
    if (!who.ticked) return .not_ticked;
    if (who.shown_at) |at| return .{ .age = @max(now - at, 0) };
    const granted = who.scopes orelse return .needs_grant;
    if (!parts.wanted(.dens, true, granted & scopes.known)) return .needs_grant;
    if (who.stored.refused) return .refused;
    return if (held) .not_read_yet else .not_answering;
}

/// Whether opening the page asks for a read of the character now.
pub fn due(who: *const Who, now: i64) bool {
    assert(who.id > 0);
    const granted = (who.scopes orelse return false) & scopes.known;
    const result = parts.wanted(.dens, who.ticked, granted) and parts.due(.dens, who.stored, now);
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
    \\<title>Mercenary dens - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Mercenary dens</h1>
    \\
);
const none_yet = html.markup("<p>No characters yet.</p>\n");
const oldest_start = html.markup("<p>Read from EVE ");
const sentence_end = html.markup(".</p>\n");
const missing_start = html.markup("<p>");
const missing_middle = html.markup(": not shown, ");
const failed_start = html.markup("<p>");
const failed_middle = html.markup(": the last read stopped, ");
const reading_start = html.markup("<p>Characters being read now: ");
const reading_end = html.markup(". <a href=\"/dens\">Look again</a> in a minute.</p>\n");
const no_dens = html.markup("<p>No mercenary dens to show.</p>\n");
const den_start = html.markup("<h2>");
const den_middle = html.markup("</h2>\n<p>");
const den_end = html.markup(".</p>\n");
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
    \\<title>Mercenary dens - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Mercenary dens</h1>
    \\<p>This page has more to show than it can hold.</p>
    \\</body>
    \\</html>
    \\
);

fn failureText(failure: dn.Failure) []const u8 {
    const result: []const u8 = switch (failure) {
        .too_many => "it has more dens or operations than are read",
        .failed => "EVE didn't answer or its answer couldn't be read",
    };
    assert(result.len > 0);
    assert(std.ascii.isLower(result[0]));
    return result;
}

fn operationStateText(state: dens.OperationState) []const u8 {
    const result: []const u8 = switch (state) {
        .available => "available",
        .started => "started",
        .completed => "completed",
        .expired => "expired",
        .removed => "removed",
        .unspecified, .unknown => "unknown",
    };
    assert(result.len > 0);
    assert(std.ascii.isLower(result[0]));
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
    assert(job.who_count <= dn.who_max and job.count <= dn.lines_max);
    assert(buffer.len > tail_reserve);
    var writer: html.Writer = .init(buffer);
    try writer.raw(page_head);
    if (job.who_count == 0) {
        try writer.raw(none_yet);
        try writer.raw(body_end);
        return writer.written();
    }
    try writeReads(&writer, job, view);
    if (job.count == 0) try writer.raw(no_dens);
    var cut = job.cut;
    var at: u32 = 0;
    while (at < job.count) {
        const end = denEnd(job, at);
        // A den that would leave no room for the page's end isn't begun.
        if (writer.len + tail_reserve >= buffer.len) {
            cut = true;
            break;
        }
        try writeDen(&writer, job, job.lines[at..end], view.now);
        at = end;
    }
    if (cut) try writer.raw(cut_note);
    try writer.raw(body_end);
    return writer.written();
}

/// Where the den whose first line is at `start` ends: its line and its operations, or
/// the operations of one den the list no longer names.
fn denEnd(job: *const Job, start: u32) u32 {
    assert(start < job.count);
    const first = &job.lines[start];
    var end = start + 1;
    while (end < job.count) : (end += 1) {
        const line = &job.lines[end];
        if (line.kind == .den or line.den_id != first.den_id or line.character_id != first.character_id) break;
    }
    assert(end <= job.count);
    assert(end > start);
    return end;
}

/// When the oldest whole read shown was, each character not shown and why, the reads
/// that stopped, and how many are read now.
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
                // A read that never ended whole still says why it stopped.
                if (who.failure) |failure| {
                    try writer.text("; the last read stopped, ");
                    try writer.text(failureText(failure));
                }
                try writer.raw(sentence_end);
                continue;
            },
        }
        if (who.failure) |failure| {
            try writer.raw(failed_start);
            try writer.text(who.nameSlice());
            try writer.raw(failed_middle);
            try writer.text(failureText(failure));
            try writer.raw(sentence_end);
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
    assert(job.who_count <= dn.who_max);
    for (job.who[0..job.who_count]) |*who| {
        if (who.id == id) return who.nameSlice();
    }
    // Every line's character was checked against the list as it was read.
    unreachable;
}

/// One den: its heading and line, then its operations.
fn writeDen(writer: *html.Writer, job: *const Job, lines: []const Line, now: i64) html.render.Error!void {
    assert(lines.len > 0);
    assert(writer.context == .text);
    const den = &lines[0];
    var digits: [64]u8 = undefined;
    try writer.raw(den_start);
    if (den.kind == .den) {
        try writer.text(std.fmt.bufPrint(&digits, "Planet {d}", .{den.planet_id}) catch unreachable);
        if (den.type_name.len > 0) {
            try writer.text(", ");
            try writer.text(den.type_name.slice());
        }
    } else try writer.text("A den no longer listed");
    try writer.raw(den_middle);
    try writer.text(whoName(job, den.character_id));
    if (den.kind == .den) try writeState(writer, den, now);
    try writer.raw(den_end);
    const operations = if (den.kind == .den) lines[1..] else lines;
    if (operations.len == 0) return;
    try writer.raw(list_start);
    for (operations) |*operation| {
        assert(operation.kind == .operation);
        try writer.raw(item_start);
        try writer.text("Operation ");
        try writer.text(operationStateText(operation.operation_state));
        if (operation.dungeon_type_id > 0) {
            try writer.text(std.fmt.bufPrint(&digits, " (dungeon {d})", .{operation.dungeon_type_id}) catch unreachable);
        }
        if (operation.expires) |at| {
            var when: [48]u8 = undefined;
            try writer.text(if (at > now) ", expires " else ", expired ");
            try writer.text(colonies_page.whenText(&when, at, now));
        }
        try writer.raw(item_end);
    }
    try writer.raw(list_end);
}

/// A den's state, infomorphs, evolution and reinforcement, or that its detail is unread.
fn writeState(writer: *html.Writer, den: *const Line, now: i64) html.render.Error!void {
    assert(den.kind == .den);
    assert(den.planet_id > 0);
    if (den.detail_at == null) return writer.text(": not read yet");
    var digits: [40]u8 = undefined;
    try writer.text(": ");
    try writer.text(dens.stateLabel(den.state));
    try writer.text(", ");
    try writer.text(mine_page.grouped(&digits, @intCast(den.infomorphs)));
    try writer.text(" infomorphs, anarchy level ");
    try writer.text(dens.levelLabel(den.anarchy_level));
    try writer.text(" (");
    try writer.text(mine_page.grouped(&digits, @intCast(den.anarchy)));
    try writer.text("), development level ");
    try writer.text(dens.levelLabel(den.development_level));
    try writer.text(" (");
    try writer.text(mine_page.grouped(&digits, @intCast(den.development)));
    try writer.text(")");
    if (den.reinforced_until) |at| {
        var when: [48]u8 = undefined;
        try writer.text(if (at > now) "; reinforced, the reinforcement ends " else "; its reinforcement ended ");
        try writer.text(colonies_page.whenText(&when, at, now));
    }
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const now_s: i64 = 1_800_000_000;

fn testWho(who: *Who, id: u32, name: []const u8, shown_at: ?i64) void {
    who.* = .{ .id = id, .name = undefined, .name_len = @intCast(name.len), .scopes = scopes.known, .ticked = true, .stored = .{}, .shown_at = shown_at, .failure = null };
    @memcpy(who.name[0..name.len], name);
}

fn testLine(line: *Line, kind: dn.Kind, den_id: u64) void {
    line.* = .{
        .kind = kind,
        .character_id = 7,
        .den_id = den_id,
        .planet_id = 40009081,
        .detail_at = if (kind == .den) now_s - 600 else null,
        .type_id = if (kind == .den) 85230 else 0,
        .type_name = .{},
        .state = .paused,
        .infomorphs = 1_200,
        .anarchy = 3,
        .anarchy_level = .level1,
        .development = 50,
        .development_level = .unknown,
        .reinforced_until = if (kind == .den) now_s + 7_200 else null,
        .dungeon_type_id = if (kind == .operation) 9 else 0,
        .expires = if (kind == .operation) now_s + 86_400 else null,
        .operation_state = if (kind == .operation) .available else .unknown,
    };
}

fn contains(page: []const u8, piece: []const u8) bool {
    return std.mem.find(u8, page, piece) != null;
}

test "dens page: a den with its state, levels and reinforcement, and its operations" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [64 * 1024]u8 = undefined;
        var held: [dn.who_max]bool = @splat(false);
    };
    const job = &static.job;
    job.init(3);
    job.done = true;
    testWho(&job.who[0], 7, "Ann <Pilot>", now_s - 600);
    testWho(&job.who[1], 8, "Bob", null);
    job.who[1].ticked = false;
    job.who[0].failure = .too_many;
    job.who_count = 2;
    testLine(&job.lines[0], .den, 11);
    const name = "Mercenary Den";
    @memcpy(job.lines[0].type_name.bytes[0..name.len], name);
    job.lines[0].type_name.len = name.len;
    testLine(&job.lines[1], .operation, 11);
    testLine(&job.lines[2], .den, 12);
    job.lines[2].detail_at = null;
    testLine(&job.lines[3], .operation, 13);
    job.lines[3].planet_id = 0;
    job.lines[3].operation_state = .unknown;
    job.count = 4;
    static.held[1] = true;
    const view: View = .{ .now = now_s, .held = &static.held };
    const page = render(&static.buffer, job, &view);
    try testing.expect(contains(page, "<h2>Planet 40009081, Mercenary Den</h2>\n<p>Ann &lt;Pilot&gt;: paused, 1,200 infomorphs, anarchy level 1 (3), development level unknown (50); reinforced, the reinforcement ends in 2 h 0 min.</p>"));
    try testing.expect(contains(page, "<li>Operation available (dungeon 9), expires in 1 d 0 h</li>"));
    try testing.expect(contains(page, "<p>Ann &lt;Pilot&gt;: not read yet.</p>"));
    try testing.expect(contains(page, "<h2>A den no longer listed</h2>\n<p>Ann &lt;Pilot&gt;.</p>\n<ul>\n<li>Operation unknown (dungeon 9), expires"));
    try testing.expect(contains(page, "<p>Bob: not shown, "));
    job.who[1].failure = .too_many;
    try testing.expect(contains(render(&static.buffer, job, &view), "; the last read stopped, it has more dens or operations than are read.</p>"));
    try testing.expect(contains(page, "<p>Ann &lt;Pilot&gt;: the last read stopped, it has more dens or operations than are read.</p>"));
    try testing.expect(contains(page, "<p>Read from EVE "));
    try testing.expect(contains(page, "<p>Characters being read now: 1."));
    try testing.expect(!contains(page, "No mercenary dens"));
}

test "dens page: no characters, no dens, and a page cut with a note" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [4 * 1024]u8 = undefined;
        var held: [dn.who_max]bool = @splat(false);
    };
    const job = &static.job;
    job.init(3);
    job.done = true;
    const view: View = .{ .now = now_s, .held = &static.held };
    try testing.expect(contains(render(&static.buffer, job, &view), "No characters yet."));
    testWho(&job.who[0], 7, "Ann", now_s);
    job.who_count = 1;
    try testing.expect(contains(render(&static.buffer, job, &view), "No mercenary dens to show."));
    for (0..40) |at| testLine(&job.lines[at], .den, at + 1);
    job.count = 40;
    const page = render(&static.buffer, job, &view);
    try testing.expect(contains(page, "Some lines were left out"));
    try testing.expect(std.mem.endsWith(u8, page, "</html>\n"));
}

test "dens page: a character is due when ticked, granted both scopes and past its gap" {
    var who: Who = undefined;
    testWho(&who, 7, "Ann", null);
    try testing.expect(due(&who, now_s));
    who.scopes = scopes.known & ~scopes.bitOf("esi-activities.read_character.v1").?;
    try testing.expect(!due(&who, now_s));
    try testing.expectEqual(Status.needs_grant, status(&who, false, now_s));
    who.scopes = scopes.known;
    who.stored = .{ .read_at = now_s - 60, .expires_at = now_s + 60, .refused = false };
    try testing.expect(!due(&who, now_s));
    who.stored.refused = true;
    try testing.expectEqual(Status.refused, status(&who, false, now_s));
}
