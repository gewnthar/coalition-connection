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
//!   choice itself. A site that sends none shows no such boxes, and says so. Each kind has
//!   a third box, "also to Discord", which works as the email one does; below, the
//!   person's Discord webhook: a field to paste one when none is set (saying so when
//!   Discord said the last one is gone, or when a pasted one was refused, with what a right
//!   one looks like), or, once set, never the address, only buttons to test and to remove
//!   it. Opening the page changes nothing. Character names are escaped as any other text.

const std = @import("std");
const fits = @import("../fits.zig");
const constants = @import("../constants.zig");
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
pub const hook_path = "/notifications/discord";
/// The query the page is sent back with after a refused webhook.
pub const refused_query = "webhook=refused";

const Job = notes.Job;
const Alert = notes.Alert;

// ---- Words -------------------------------------------------------------------------------

const head = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Notifications - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Notifications</h1>
    \\
);
const times_in = html.markup("<p>Times are in ");
const times_end = html.markup(".</p>\n");
const times_utc = html.markup("<p>Times are in UTC. Set a timezone on <a href=\"/account\">your account page</a> to see your own.</p>\n");
const none = html.markup("<p>No alerts yet.</p>\n");
const lists_stopped = html.markup("<p>Some of your characters' or their corporations' contracts or projects run to more pages at EVE " ++
    std.fmt.comptimePrint("than this site reads at once ({d} for contracts, {d} for projects). ", .{ constants.contracts_pages_max, constants.projects_pages_max }) ++
    "No alert is told about those contracts until there are fewer; projects are read on from where the last read stopped, " ++
    "and told about once a read reaches their end.</p>\n");
const seen_start = html.markup("<form method=\"post\" action=\"" ++ seen_path ++ "\"><input type=\"hidden\" name=\"up_to\"");
const seen_end = html.markup("><button type=\"submit\">Mark all as read</button></form>\n");
const table_start = html.markup("<table>\n<thead><tr><th>When</th><th>Character</th><th>What happened</th><th></th></tr></thead>\n<tbody>\n");
const table_end = html.markup("</tbody>\n</table>\n");
const row_start = html.markup("<tr><td>");
const cell = html.markup("</td><td>");
const link_end = html.markup("</a>");
const new_mark = html.markup("</td><td>New</td></tr>\n");
const row_end = html.markup("</td><td></td></tr>\n");
const kinds_start = html.markup("<h2>Alerts to keep</h2>\n<form method=\"post\" action=\"" ++ kinds_path ++ "\">\n");
const kinds_end = html.markup("<p><button type=\"submit\">Save</button></p>\n</form>\n");
const page_end = html.markup("</body>\n</html>\n");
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
/// Each kind's third box, to Discord, checked or not.
const discord_boxes: [kinds.all.len][2]html.Markup = boxes: {
    var boxes: [kinds.all.len][2]html.Markup = undefined;
    for (kinds.all, 0..) |kind, index| {
        const input = std.fmt.comptimePrint("<p><label><input type=\"checkbox\" name=\"discord\" value=\"{d}\"", .{kind.id});
        const rest = "> also to Discord</label></p>\n";
        boxes[index] = .{ html.markup(input ++ rest), html.markup(input ++ " checked" ++ rest) };
    }
    break :boxes boxes;
};
const hook_head = html.markup("<h2>Discord</h2>\n");
const hook_none = html.markup("<p>No Discord webhook is set, so no alert goes to Discord.</p>\n");
const hook_lost = html.markup("<p>Discord said your webhook is gone, so it was forgotten. Paste a new one to post alerts again.</p>\n");
const hook_refused = html.markup("<p>That isn't a Discord webhook. A right one looks like " ++
    "https://discord.com/api/webhooks/123456789012345678/abc-DEF_ghi: in Discord, a channel's settings, " ++
    "Integrations, Webhooks, Copy Webhook URL.</p>\n");
const hook_form = html.markup("<form method=\"post\" action=\"" ++ hook_path ++ "\"><input type=\"hidden\" name=\"action\" value=\"set\">" ++
    "<p><label>Webhook <input type=\"password\" name=\"webhook\" autocomplete=\"off\" required maxlength=\"256\"></label> " ++
    "<button type=\"submit\">Set webhook</button></p></form>\n");
const hook_set = html.markup("<p>A webhook is set. It is kept sealed, and never shown again. " ++
    "Paste another below to replace it.</p>\n<form method=\"post\" action=\"" ++ hook_path ++ "\">" ++
    "<input type=\"hidden\" name=\"action\" value=\"test\"><button type=\"submit\">Post a test line</button></form>\n" ++
    "<form method=\"post\" action=\"" ++ hook_path ++ "\"><input type=\"hidden\" name=\"action\" value=\"remove\">" ++
    "<button type=\"submit\">Remove the webhook</button></form>\n");
const hook_note = html.markup("<p>Posts gather a few minutes of alerts and list up to 20, with no mentions. " ++
    "A test posts one line, at most once a minute. If Discord's answer to a post is lost, the post is tried again, " ++
    "so it may show twice.</p>\n");
const emails_note = html.markup("<p>Emails gather a few minutes of alerts, at most one an hour, " ++
    "and each lists up to 20, with a link to stop them.</p>\n");

/// The longest page: its fixed parts and every alert at its longest.
pub const page_size_max: u32 = size: {
    var fixed: u32 = head.trusted_bytes.len + times_utc.trusted_bytes.len + seen_start.trusted_bytes.len + 40 +
        seen_end.trusted_bytes.len + table_start.trusted_bytes.len + table_end.trusted_bytes.len +
        kinds_start.trusted_bytes.len + kinds_end.trusted_bytes.len + page_end.trusted_bytes.len + 64 + lists_stopped.trusted_bytes.len +
        hook_head.trusted_bytes.len + hook_refused.trusted_bytes.len + @max(hook_none.trusted_bytes.len, hook_lost.trusted_bytes.len) +
        hook_set.trusted_bytes.len + hook_form.trusted_bytes.len + hook_note.trusted_bytes.len;
    for (kind_boxes[0..], kind_needs[0..], email_boxes[0..], discord_boxes[0..]) |boxes, needs, email, discord| {
        fixed += boxes[1].trusted_bytes.len + needs.trusted_bytes.len + kind_end.trusted_bytes.len + email[1].trusted_bytes.len +
            discord[1].trusted_bytes.len;
    }
    fixed += @max(no_email.trusted_bytes.len, no_address.trusted_bytes.len, alerts_off.trusted_bytes.len) + emails_note.trusted_bytes.len;
    const row: u32 = row_start.trusted_bytes.len + 32 + cell.trusted_bytes.len + 40 + users.name_size_max * html.render.escape_expansion_max +
        link_end.trusted_bytes.len + cell.trusted_bytes.len + kinds.words_size_max * html.render.escape_expansion_max + new_mark.trusted_bytes.len;
    break :size fixed + notes.shown_max * row;
};

comptime {
    assert(page_size_max < 512 * 1024);
    assert(std.mem.startsWith(u8, seen_path, path ++ "/") and std.mem.startsWith(u8, kinds_path, path ++ "/"));
}

/// Writes the page for `job` into `buffer`, with the email boxes when the site sends email
/// (`mail_on`), and the note on a refused webhook when the page comes back after one
/// (`refused`); a page that doesn't fit is a short one that says so, never cut.
pub fn render(buffer: []u8, job: *const Job, mail_on: bool, refused: bool) []const u8 {
    assert(buffer.len >= too_long.trusted_bytes.len);
    assert(job.done and job.failure == null);
    var zone: tz.Zone = undefined;
    const zoned = job.timezone.len > 0 and (if (tz.load(job.timezone.slice(), &zone)) |_| true else |_| false);
    const written = write(buffer, job, if (zoned) &zone else null, mail_on, refused) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn write(buffer: []u8, job: *const Job, zone: ?*const tz.Zone, mail_on: bool, refused: bool) html.render.Error![]const u8 {
    assert(job.done and job.count <= notes.shown_max);
    var writer: html.Writer = .init(buffer);
    try writer.raw(head);
    if (zone == null) try writer.raw(times_utc) else {
        try writer.raw(times_in);
        try writer.text(job.timezone.slice());
        try writer.raw(times_end);
    }
    if (job.lists_stopped > 0) try writer.raw(lists_stopped);
    const alerts = job.shown();
    if (alerts.len == 0) try writer.raw(none) else {
        // The newest shown, which the button marks up to: never one that came since.
        var digits: [24]u8 = undefined;
        try writer.raw(seen_start);
        try writer.attribute("value", fits.print(&digits, "{d}", .{alerts[0].id}));
        try writer.raw(seen_end);
        try writer.raw(table_start);
        for (alerts) |*alert| try writeAlert(&writer, alert, job.seen_id, zone);
        try writer.raw(table_end);
    }
    try writeKinds(&writer, job, mail_on);
    try writeHook(&writer, job, refused);
    try writer.raw(page_end);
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
    comptime assert(kinds.all.len == 8);
    assert(kinds.eventFits(alert.kind, @backingInt(alert.event)));
    // The words go in as text, escaped: a planet's carry a system's name.
    var words: [kinds.words_size_max]u8 = undefined;
    // Words from storage of at most `about_words_size_max` bytes, and a time of at most 32.
    comptime assert(kinds.wordsSize(kinds.about_words_size_max) <= words.len and time.len <= 32);
    var said: std.Io.Writer = .fixed(&words);
    const about = if (alert.about) |at| mine_page.timeText(&time, zone, at) else null;
    kinds.writeWords(&said, alert.kind, alert.event, about, alert.planetSlice()) catch unreachable;
    try writer.text(said.buffered());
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
        if ((job.discord & bit) != 0) try writer.raw(discord_boxes[index][1]) else try writer.raw(discord_boxes[index][0]);
    }
    if (mail_on) try writer.raw(emails_note);
    try writer.raw(kinds_end);
}

/// The Discord section: the webhook's state, and its forms.
fn writeHook(writer: *html.Writer, job: *const Job, refused: bool) html.render.Error!void {
    assert(job.discord & ~job.chosen == 0);
    assert(@backingInt(job.hook) <= 2);
    try writer.raw(hook_head);
    if (refused) try writer.raw(hook_refused);
    switch (job.hook) {
        .none => try writer.raw(hook_none),
        .lost => try writer.raw(hook_lost),
        .set => try writer.raw(hook_set),
    }
    try writer.raw(hook_form);
    try writer.raw(hook_note);
}

/// Whether the page's target is the one a refused webhook sends it back to.
pub fn refusedOfTarget(target: []const u8) bool {
    const at = std.mem.findScalar(u8, target, '?') orelse return false;
    assert(at < target.len);
    return std.mem.eql(u8, target[at + 1 ..], refused_query);
}

/// What the kinds form chose: the kinds, and those also by email and to Discord.
pub const Choice = struct { set: kinds.Set = 0, emailed: kinds.Set = 0, discord: kinds.Set = 0 };

const form_names = [_][]const u8{ "kind=", "email=", "discord=" };

/// The kinds form's body: every field is "kind=<number>", "email=<number>" or
/// "discord=<number>" naming a kind the table has, each at most once; a kind by email or
/// to Discord is chosen too; none ticked sends an empty body. Null for any other body.
pub fn kindsOfForm(body: []const u8) ?Choice {
    var choice: Choice = .{};
    if (body.len == 0) return choice;
    var fields = std.mem.splitScalar(u8, body, '&');
    var count: u32 = 0;
    while (fields.next()) |field| : (count += 1) {
        assert(count <= body.len);
        const which = for (form_names, 0..) |name, index| {
            if (std.mem.startsWith(u8, field, name)) break index;
        } else return null;
        const digits = field[form_names[which].len..];
        if (digits.len == 0 or digits.len > 2) return null;
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
        const id = std.fmt.parseUnsigned(u8, digits, 10) catch return null;
        const kind = kinds.byId(id) catch return null;
        const bit = @as(kinds.Set, 1) << kind.id;
        const into = switch (which) {
            0 => &choice.set,
            1 => &choice.emailed,
            else => &choice.discord,
        };
        if ((into.* & bit) != 0) return null;
        into.* |= bit;
    }
    // Ticking "also by email" or "also to Discord" turns the kind on too.
    choice.set |= choice.emailed | choice.discord;
    assert(choice.set & ~kinds.known == 0 and choice.emailed & ~choice.set == 0 and choice.discord & ~choice.set == 0);
    assert(@popCount(choice.set) + @popCount(choice.emailed) + @popCount(choice.discord) >= count);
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
    job.init(5, .read, 0, 0, 0, 0);
    job.done = true;
    job.seen_id = 7;
    job.chosen = 2;
    job.ticked = 0;
    testAlert(&job.alerts[0], 9, "Ann <b>", .stopped, null);
    testAlert(&job.alerts[1], 8, "Ann Bee", .ending, 1_800_003_600);
    testAlert(&job.alerts[2], 7, "Bob Sea", .stopped, 1_799_999_000);
    job.count = 3;
    const page = render(&static.buffer, job, false, false);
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
    job.ticked = 2 | 16 | 32 | 64 | 128 | 256 | (@as(features.Set, 1) << kinds.all[kinds.stockpiles_short - 1].feature);
    job.chosen = 0;
    job.count = 0;
    const empty = render(&static.buffer, job, false, false);
    try testing.expect(contains(empty, "<p>No alerts yet.</p>"));
    try testing.expect(!contains(empty, "than this site reads"));
    job.lists_stopped = 1;
    try testing.expect(contains(render(&static.buffer, job, false, false), "than this site reads at once (5 for contracts, 10 for projects)"));
    job.lists_stopped = 0;
    try testing.expect(!contains(empty, "up_to"));
    try testing.expect(contains(empty, "value=\"1\"> Skill queues</label>"));
    try testing.expect(!contains(empty, "It needs"));
    // A buffer too small gets the short page.
    var small: [512]u8 = undefined;
    job.count = 3;
    try testing.expect(contains(render(&small, job, false, false), "too long to show"));
}

test "notifications page: email boxes only when the site sends email, and why one can't go" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [page_size_max]u8 = undefined;
    };
    const job = &static.job;
    job.init(5, .read, 0, 0, 0, 0);
    job.done = true;
    job.chosen = 2;
    job.emailed = 2;
    job.ticked = 2;
    job.reach = .no_address;
    const unaddressed = render(&static.buffer, job, true, false);
    try testing.expect(contains(unaddressed, "you have no confirmed address. Set one on <a href=\"/account\">"));
    try testing.expect(contains(unaddressed, "<input type=\"checkbox\" name=\"email\" value=\"1\" checked> also by email</label>"));
    try testing.expect(!contains(unaddressed, "This site sends no emails"));
    job.reach = .alerts_off;
    job.emailed = 0;
    const off = render(&static.buffer, job, true, false);
    try testing.expect(contains(off, "while the Alerts choice on <a href=\"/account\">your account page</a> is off"));
    try testing.expect(contains(off, "name=\"email\" value=\"1\"> also by email"));
    job.reach = .reachable;
    const reachable = render(&static.buffer, job, true, false);
    try testing.expect(!contains(reachable, "can't go"));
    try testing.expect(contains(reachable, "at most one an hour"));
}

test "notifications page: a planet's alert names the planet, escaped" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [page_size_max]u8 = undefined;
    };
    const job = &static.job;
    job.init(5, .read, 0, 0, 0, 0);
    job.done = true;
    job.chosen = 4;
    job.ticked = 16;
    testAlert(&job.alerts[0], 3, "Ann Bee", .ending, 1_800_003_600);
    job.alerts[0].kind = kinds.planet_extractors;
    const words = "J<i>ta, Lava planet";
    @memcpy(job.alerts[0].planet[0..words.len], words);
    job.alerts[0].planet_len = words.len;
    job.count = 1;
    const page = render(&static.buffer, job, false, false);
    try testing.expect(contains(page, "Ann Bee</a></td><td>An extractor stops within 4 hours, at 2027-01-15 09:00 on J&lt;i&gt;ta, Lava planet</td>"));
    try testing.expect(contains(page, "value=\"2\" checked> Planet extractors</label>"));
}

test "notifications page: the Discord boxes and the webhook, never its address" {
    const static = struct {
        var job: Job = undefined;
        var buffer: [page_size_max]u8 = undefined;
    };
    const job = &static.job;
    job.init(5, .read, 0, 0, 0, 0);
    job.done = true;
    job.chosen = 2;
    job.discord = 2;
    job.ticked = 2;
    const unset = render(&static.buffer, job, false, false);
    try testing.expect(contains(unset, "<input type=\"checkbox\" name=\"discord\" value=\"1\" checked> also to Discord</label>"));
    try testing.expect(contains(unset, "No Discord webhook is set"));
    try testing.expect(contains(unset, "name=\"webhook\""));
    try testing.expect(!contains(unset, "isn't a Discord webhook"));
    try testing.expect(!contains(unset, "Post a test line"));
    try testing.expect(std.mem.endsWith(u8, unset, "</body>\n</html>\n"));
    job.hook = .set;
    job.discord = 0;
    const set = render(&static.buffer, job, false, true);
    try testing.expect(contains(set, "name=\"discord\" value=\"1\"> also to Discord"));
    try testing.expect(contains(set, "A webhook is set. It is kept sealed"));
    try testing.expect(contains(set, "value=\"test\"><button type=\"submit\">Post a test line"));
    try testing.expect(contains(set, "value=\"remove\">"));
    try testing.expect(contains(set, "isn't a Discord webhook. A right one looks like https://discord.com/api/webhooks/"));
    job.hook = .lost;
    try testing.expect(contains(render(&static.buffer, job, false, false), "Discord said your webhook is gone"));
    try testing.expect(refusedOfTarget("/notifications?webhook=refused"));
    try testing.expect(!refusedOfTarget("/notifications"));
    try testing.expect(!refusedOfTarget("/notifications?webhook=refusedx"));
}

test "notifications page: forms parse only what the page sends" {
    try testing.expectEqual(@as(?Choice, .{}), kindsOfForm(""));
    try testing.expectEqual(@as(?Choice, .{ .set = 2 }), kindsOfForm("kind=1"));
    try testing.expectEqual(@as(?Choice, .{ .set = 2, .emailed = 2 }), kindsOfForm("kind=1&email=1"));
    // By email alone turns the kind on too.
    try testing.expectEqual(@as(?Choice, .{ .set = 2, .emailed = 2 }), kindsOfForm("email=1"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("kind=1&kind=1"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("email=1&email=1"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("kind=9"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("email=9"));
    try testing.expectEqual(@as(?Choice, .{ .set = 256 }), kindsOfForm("kind=8"));
    try testing.expectEqual(@as(?Choice, .{ .set = 6, .emailed = 4 }), kindsOfForm("kind=1&email=2"));
    try testing.expectEqual(@as(?Choice, .{ .set = 2, .emailed = 2, .discord = 2 }), kindsOfForm("kind=1&email=1&discord=1"));
    try testing.expectEqual(@as(?Choice, .{ .set = 2, .discord = 2 }), kindsOfForm("discord=1"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("discord=1&discord=1"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("discord=9"));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("kind="));
    try testing.expectEqual(@as(?Choice, null), kindsOfForm("other=1"));
    try testing.expectEqual(@as(?i64, 42), upToOfForm("up_to=42"));
    try testing.expectEqual(@as(?i64, null), upToOfForm("up_to=0"));
    try testing.expectEqual(@as(?i64, null), upToOfForm("up_to="));
    try testing.expectEqual(@as(?i64, null), upToOfForm("up_to=4x"));
    try testing.expectEqual(@as(?i64, null), upToOfForm("up_to=1234567890123456789"));
    try testing.expectEqual(@as(?i64, null), upToOfForm("kind=1"));
}
