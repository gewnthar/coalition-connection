//! The notifications page (roadmap core 78, first half): a pilot's newest alerts and the
//! kinds they turned on, written from one job's rows (src/users/notifications.zig).
//!
//!   `/notifications` shows the newest 200 alerts, newest first: when it was made, the
//!   character, and what happened, in the pilot's timezone (UTC when none is set, and the
//!   page says which), with the ones newer than the pilot's read mark marked new. A button
//!   marks as read everything up to the newest alert the page showed, never one that came
//!   since. Below, the kinds as checkboxes with one save button; a kind whose feature isn't
//!   ticked says so and links to /characters. When the site sends email, each kind has a
//!   second box, "also by email", off at first, and ticking it turns the kind on too; when
//!   an email can't reach the pilot, the page says why (no confirmed address, or the Alerts
//!   choice on the account page off) and links to the account page, never changing that
//!   choice itself. A site that sends none shows no such boxes, and says so. Opening the
//!   page changes nothing. Character names are escaped as any other text.

const std = @import("std");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const tz = @import("../tz/root.zig");
const kinds = @import("../alerts/kinds.zig");
const features = @import("../users/features.zig");
const users = @import("../users/root.zig");
const notes = @import("../users/notifications.zig");
const mine_page = @import("my_characters_page.zig");

pub const path = "/notifications";
pub const seen_path = "/notifications/seen";
pub const kinds_path = "/notifications/kinds";

const Job = notes.Job;
const Alert = notes.Alert;

// ---- Words -------------------------------------------------------------------------------

const head = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Notifications - Coalition Connection</title>
    \\</head>
    \\<body>
    \\<h1>Notifications</h1>
    \\<p><a href="/">Home</a> | <a href="/my-characters">My characters</a> | <a href="/characters">Manage characters and features</a></p>
    \\
);
const times_in = html.markup("<p>Times are in ");
const times_end = html.markup(".</p>\n");
const times_utc = html.markup("<p>Times are in UTC. Set a timezone on <a href=\"/account\">your account page</a> to see your own.</p>\n");
const none = html.markup("<p>No alerts yet.</p>\n");
const seen_start = html.markup("<form method=\"post\" action=\"" ++ seen_path ++ "\"><input type=\"hidden\" name=\"up_to\"");
const seen_end = html.markup("><button type=\"submit\">Mark all as read</button></form>\n");
const table_start = html.markup("<table>\n<thead><tr><th>When</th><th>Character</th><th>What happened</th><th></th></tr></thead>\n<tbody>\n");
const table_end = html.markup("</tbody>\n</table>\n");
const row_start = html.markup("<tr><td>");
const cell = html.markup("</td><td>");
const link_end = html.markup("</a>");
const new_mark = html.markup("</td><td>New</td></tr>\n");
const row_end = html.markup("</td><td></td></tr>\n");
const ending_text = html.markup(kinds.queue_ending);
const stopped_text = html.markup(kinds.queue_stopped);
const stopped_at = html.markup(kinds.queue_stopped_at);
const stopped_at_end = html.markup(kinds.queue_stopped_at_end);
const kinds_start = html.markup("<h2>Alerts to keep</h2>\n<form method=\"post\" action=\"" ++ kinds_path ++ "\">\n");
const kinds_end = html.markup("<p><button type=\"submit\">Save</button></p>\n</form>\n</body>\n</html>\n");
const too_long = html.markup("<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<title>Notifications - Coalition Connection</title>\n</head>\n<body>\n<p>This page is too long to show.</p>\n</body>\n</html>\n");

/// Each kind's checkbox, checked or not, and the note for a kind whose feature isn't ticked.
const kind_boxes: [kinds.all.len][2]html.Markup = boxes: {
    var boxes: [kinds.all.len][2]html.Markup = undefined;
    for (kinds.all, 0..) |kind, index| {
        const input = std.fmt.comptimePrint("<p><label><input type=\"checkbox\" name=\"kind\" value=\"{d}\"", .{kind.id});
        const rest = "> " ++ kind.name ++ "</label>: " ++ kind.tells;
        boxes[index] = .{ html.markup(input ++ rest), html.markup(input ++ " checked" ++ rest) };
    }
    break :boxes boxes;
};
const kind_needs: [kinds.all.len]html.Markup = needs: {
    var needs: [kinds.all.len]html.Markup = undefined;
    for (kinds.all, 0..) |kind, index| {
        const feature = features.byId(kind.feature) catch unreachable;
        needs[index] = html.markup(" It needs " ++ feature.name ++ " ticked on <a href=\"/characters\">the characters page</a>.");
    }
    break :needs needs;
};
const kind_end = html.markup("</p>\n");

/// Each kind's second box, by email, checked or not.
const email_boxes: [kinds.all.len][2]html.Markup = boxes: {
    var boxes: [kinds.all.len][2]html.Markup = undefined;
    for (kinds.all, 0..) |kind, index| {
        const input = std.fmt.comptimePrint("<p><label><input type=\"checkbox\" name=\"email\" value=\"{d}\"", .{kind.id});
        const rest = "> also by email</label></p>\n";
        boxes[index] = .{ html.markup(input ++ rest), html.markup(input ++ " checked" ++ rest) };
    }
    break :boxes boxes;
};
const no_email = html.markup("<p>This site sends no emails, so alerts are shown only here.</p>\n");
const no_address = html.markup("<p>Alert emails can't go to you yet: you have no confirmed address. " ++
    "Set one on <a href=\"/account\">your account page</a>.</p>\n");
const alerts_off = html.markup("<p>Alert emails can't go to you while the Alerts choice on " ++
    "<a href=\"/account\">your account page</a> is off.</p>\n");
const emails_note = html.markup("<p>Emails gather a few minutes of alerts, at most one an hour, " ++
    "and each lists up to 20, with a link to stop them.</p>\n");

/// The longest page: its fixed parts and every alert at its longest.
pub const page_size_max: u32 = size: {
    var fixed: u32 = head.trusted_bytes.len + times_utc.trusted_bytes.len + seen_start.trusted_bytes.len + 40 +
        seen_end.trusted_bytes.len + table_start.trusted_bytes.len + table_end.trusted_bytes.len +
        kinds_start.trusted_bytes.len + kinds_end.trusted_bytes.len + 64;
    for (kind_boxes[0..], kind_needs[0..], email_boxes[0..]) |boxes, needs, email| {
        fixed += boxes[1].trusted_bytes.len + needs.trusted_bytes.len + kind_end.trusted_bytes.len + email[1].trusted_bytes.len;
    }
    fixed += @max(no_email.trusted_bytes.len, no_address.trusted_bytes.len, alerts_off.trusted_bytes.len) + emails_note.trusted_bytes.len;
    const row: u32 = row_start.trusted_bytes.len + 32 + cell.trusted_bytes.len + 40 + users.name_size_max * html.render.escape_expansion_max +
        link_end.trusted_bytes.len + cell.trusted_bytes.len + stopped_text.trusted_bytes.len + stopped_at.trusted_bytes.len + 32 +
        stopped_at_end.trusted_bytes.len + ending_text.trusted_bytes.len + new_mark.trusted_bytes.len;
    break :size fixed + notes.shown_max * row;
};

comptime {
    assert(page_size_max < 512 * 1024);
    assert(std.mem.startsWith(u8, seen_path, path ++ "/") and std.mem.startsWith(u8, kinds_path, path ++ "/"));
}

/// Writes the page for `job` into `buffer`, with the email boxes when the site sends email
/// (`mail_on`); a page that doesn't fit is a short one that says so, never cut.
pub fn render(buffer: []u8, job: *const Job, mail_on: bool) []const u8 {
    assert(buffer.len >= too_long.trusted_bytes.len);
    assert(job.done and job.failure == null);
    var zone: tz.Zone = undefined;
    const zoned = job.timezone.len > 0 and (if (tz.load(job.timezone.slice(), &zone)) |_| true else |_| false);
    const written = write(buffer, job, if (zoned) &zone else null, mail_on) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn write(buffer: []u8, job: *const Job, zone: ?*const tz.Zone, mail_on: bool) html.render.Error![]const u8 {
    assert(job.done and job.count <= notes.shown_max);
    var writer: html.Writer = .init(buffer);
    try writer.raw(head);
    if (zone == null) try writer.raw(times_utc) else {
        try writer.raw(times_in);
        try writer.text(job.timezone.slice());
        try writer.raw(times_end);
    }
    const alerts = job.shown();
    if (alerts.len == 0) try writer.raw(none) else {
        // The newest shown, which the button marks up to: never one that came since.
        var digits: [24]u8 = undefined;
        try writer.raw(seen_start);
        try writer.attribute("value", std.fmt.bufPrint(&digits, "{d}", .{alerts[0].id}) catch unreachable);
        try writer.raw(seen_end);
        try writer.raw(table_start);
        for (alerts) |*alert| try writeAlert(&writer, alert, job.seen_id, zone);
        try writer.raw(table_end);
    }
    try writeKinds(&writer, job, mail_on);
    assert(writer.written().len > head.trusted_bytes.len);
    return writer.written();
}

fn writeAlert(writer: *html.Writer, alert: *const Alert, seen_id: i64, zone: ?*const tz.Zone) html.render.Error!void {
    assert(alert.id > 0 and seen_id >= 0);
    var time: [32]u8 = undefined;
    try writer.raw(row_start);
    try writer.text(mine_page.timeText(&time, zone, alert.made));
    try writer.raw(cell);
    try writer.numberedLink("/my-characters/", alert.character_id);
    try writer.text(alert.nameSlice());
    try writer.raw(link_end);
    try writer.raw(cell);
    assert(alert.kind == kinds.skill_queues);
    switch (alert.event) {
        .ending => {
            try writer.raw(ending_text);
            try writer.text(if (alert.about) |about| mine_page.timeText(&time, zone, about) else kinds.queue_ending_unknown);
        },
        .stopped => {
            try writer.raw(stopped_text);
            if (alert.about) |about| {
                try writer.raw(stopped_at);
                try writer.text(mine_page.timeText(&time, zone, about));
                try writer.raw(stopped_at_end);
            }
        },
    }
    if (alert.id > seen_id) try writer.raw(new_mark) else try writer.raw(row_end);
}

fn writeKinds(writer: *html.Writer, job: *const Job, mail_on: bool) html.render.Error!void {
    assert(job.chosen & ~kinds.known == 0 and job.emailed & ~job.chosen == 0);
    assert(job.ticked & ~features.known == 0);
    try writer.raw(kinds_start);
    if (!mail_on) try writer.raw(no_email) else switch (job.reach) {
        .no_address => try writer.raw(no_address),
        .alerts_off => try writer.raw(alerts_off),
        .reachable => {},
    }
    inline for (kinds.all, 0..) |kind, index| {
        const bit = @as(kinds.Set, 1) << kind.id;
        if ((job.chosen & bit) != 0) try writer.raw(kind_boxes[index][1]) else try writer.raw(kind_boxes[index][0]);
        if ((job.ticked & (@as(features.Set, 1) << kind.feature)) == 0) try writer.raw(kind_needs[index]);
        try writer.raw(kind_end);
        if (mail_on) {
            if ((job.emailed & bit) != 0) try writer.raw(email_boxes[index][1]) else try writer.raw(email_boxes[index][0]);
        }
    }
    if (mail_on) try writer.raw(emails_note);
    try writer.raw(kinds_end);
}

/// What the kinds form chose: the kinds, and those also by email.
pub const Choice = struct { set: kinds.Set = 0, emailed: kinds.Set = 0 };

/// The kinds form's body: every field is "kind=<number>" or "email=<number>" naming a kind
/// the table has, each at most once; a kind by email is chosen too; none ticked sends an
/// empty body. Null for any other body.
pub fn kindsOfForm(body: []const u8) ?Choice {
    var choice: Choice = .{};
    if (body.len == 0) return choice;
    var fields = std.mem.splitScalar(u8, body, '&');
    var count: u32 = 0;
    while (fields.next()) |field| : (count += 1) {
        assert(count <= body.len);
        const by_email = std.mem.startsWith(u8, field, "email=");
        if (!by_email and !std.mem.startsWith(u8, field, "kind=")) return null;
        const digits = field[if (by_email) "email=".len else "kind=".len..];
        if (digits.len == 0 or digits.len > 2) return null;
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
        const id = std.fmt.parseUnsigned(u8, digits, 10) catch return null;
        const kind = kinds.byId(id) catch return null;
        const bit = @as(kinds.Set, 1) << kind.id;
        const into = if (by_email) &choice.emailed else &choice.set;
        if ((into.* & bit) != 0) return null;
        into.* |= bit;
    }
    // Ticking "also by email" turns the kind on too.
    choice.set |= choice.emailed;
    assert(choice.set & ~kinds.known == 0 and choice.emailed & ~choice.set == 0);
    assert(@popCount(choice.set) + @popCount(choice.emailed) >= count);
    return choice;
}

/// The read form's body: exactly "up_to=<digits>", a positive alert ID. Null otherwise.
pub fn upToOfForm(body: []const u8) ?i64 {
    const prefix = "up_to=";
    assert(body.len <= std.math.maxInt(u32));
    if (!std.mem.startsWith(u8, body, prefix)) return null;
    const digits = body[prefix.len..];
    if (digits.len == 0 or digits.len > 18) return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    const id = std.fmt.parseUnsigned(i64, digits, 10) catch return null;
    if (id == 0) return null;
    assert(prefix.len + digits.len == body.len);
    return id;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

fn testAlert(alert: *Alert, id: i64, name: []const u8, event: notes.Event, about: ?i64) void {
    alert.* = .{ .id = id, .character_id = 90000001, .name_len = @intCast(name.len), .name = undefined, .kind = 1, .event = event, .about = about, .made = 1_800_000_000 };
    @memcpy(alert.name[0..name.len], name);
}

test "notifications page: alerts newest first, new ones marked, names escaped, the mark up to the newest" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [page_size_max]u8 = undefined;
    };
    const job = &static.job;
    job.init(5, .read, 0, 0, 0);
    job.done = true;
    job.seen_id = 7;
    job.chosen = 2;
    job.ticked = 0;
    testAlert(&job.alerts[0], 9, "Ann <b>", .stopped, null);
    testAlert(&job.alerts[1], 8, "Ann Bee", .ending, 1_800_003_600);
    testAlert(&job.alerts[2], 7, "Bob Sea", .stopped, 1_799_999_000);
    job.count = 3;
    const page = render(&static.buffer, job, false);
    try testing.expect(contains(page, "<input type=\"hidden\" name=\"up_to\" value=\"9\">"));
    try testing.expect(contains(page, "This site sends no emails"));
    try testing.expect(!contains(page, "name=\"email\""));
    try testing.expect(contains(page, "Ann &lt;b&gt;</a></td><td>Skill queue has stopped</td><td>New</td></tr>"));
    try testing.expect(contains(page, "Skill queue ends within a day, at 2027-01-15 09:00</td><td>New</td></tr>"));
    try testing.expect(contains(page, "Bob Sea</a></td><td>Skill queue has stopped (it ended 2027-01-15 07:43)</td><td></td></tr>"));
    try testing.expect(contains(page, "<a href=\"/my-characters/90000001\">"));
    try testing.expect(contains(page, "Times are in UTC."));
    try testing.expect(contains(page, "value=\"1\" checked> Skill queues</label>"));
    try testing.expect(contains(page, "It needs My characters ticked on <a href=\"/characters\">"));
    // The feature ticked and nothing chosen: no note, an empty box; no alerts: none listed.
    job.ticked = 2;
    job.chosen = 0;
    job.count = 0;
    const empty = render(&static.buffer, job, false);
    try testing.expect(contains(empty, "<p>No alerts yet.</p>"));
    try testing.expect(!contains(empty, "up_to"));
    try testing.expect(contains(empty, "value=\"1\"> Skill queues</label>"));
    try testing.expect(!contains(empty, "It needs"));
    // A buffer too small gets the short page.
    var small: [512]u8 = undefined;
    job.count = 3;
    try testing.expect(contains(render(&small, job, false), "too long to show"));
}

test "notifications page: email boxes only when the site sends email, and why one can't go" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [page_size_max]u8 = undefined;
    };
    const job = &static.job;
    job.init(5, .read, 0, 0, 0);
    job.done = true;
    job.chosen = 2;
    job.emailed = 2;
    job.ticked = 2;
    job.reach = .no_address;
    const unaddressed = render(&static.buffer, job, true);
    try testing.expect(contains(unaddressed, "you have no confirmed address. Set one on <a href=\"/account\">"));
    try testing.expect(contains(unaddressed, "<input type=\"checkbox\" name=\"email\" value=\"1\" checked> also by email</label>"));
    try testing.expect(!contains(unaddressed, "This site sends no emails"));
    job.reach = .alerts_off;
    job.emailed = 0;
    const off = render(&static.buffer, job, true);
    try testing.expect(contains(off, "while the Alerts choice on <a href=\"/account\">your account page</a> is off"));
    try testing.expect(contains(off, "name=\"email\" value=\"1\"> also by email"));
    job.reach = .reachable;
    const reachable = render(&static.buffer, job, true);
    try testing.expect(!contains(reachable, "can't go"));
    try testing.expect(contains(reachable, "at most one an hour"));
}

test "notifications page: forms parse only what the page sends" {
    try testing.expectEqual(@as(?Choice, .{}), kindsOfForm(""));
    try testing.expectEqual(@as(?Choice, .{ .set = 2 }), kindsOfForm("kind=1"));
    try testing.expectEqual(@as(?Choice, .{ .set = 2, .emailed = 2 }), kindsOfForm("kind=1&email=1"));
    // By email alone turns the kind on too.
    try testing.expectEqual(@as(?Choice, .{ .set = 2, .emailed = 2 }), kindsOfForm("email=1"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("kind=1&kind=1"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("email=1&email=1"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("kind=2"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("email=2"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("kind="));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("other=1"));
    try testing.expectEqual(@as(?i64, 42), upToOfForm("up_to=42"));
    try testing.expectEqual(@as(?i64, null), upToOfForm("up_to=0"));
    try testing.expectEqual(@as(?i64, null), upToOfForm("up_to="));
    try testing.expectEqual(@as(?i64, null), upToOfForm("up_to=4x"));
    try testing.expectEqual(@as(?i64, null), upToOfForm("up_to=1234567890123456789"));
    try testing.expectEqual(@as(?i64, null), upToOfForm("kind=1"));
}
