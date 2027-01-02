//! The fleets page (roadmap core 93): a commander records who is in their fleet.
//!
//! Job:
//!   `render` writes the page from its read (src/users/fats_page.zig): for a commander, a
//!   Record form with each of their characters whose token holds the fleet scope, each
//!   character's last ask in words of its own, a Grant form for one without the scope, a
//!   form that makes a join link, and the newest records they may change, each with forms
//!   to take someone off or remove it whole. For anyone else, a line that says who may
//!   record fleets. `parseForm` reads the page's one POST (`/fleets`), whose `do` field
//!   names the form. `renderNotice` writes what a form did; `renderJoin` the page a join
//!   link opens, whose button alone counts the pilot.
//!
//! Inputs:
//!   The ended read; a form's body (untrusted, checked by name).
//!
//! Outputs:
//!   Pages, every name escaped.
//!
//! Limits (src/constants.zig): fleet_name_size_max, and the read's.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const fits = @import("../fits.zig");
const html = @import("../html/root.zig");
const civil = @import("../tz/civil.zig");
const forms = @import("../admin/group_forms.zig");
const form = @import("form.zig");
const fats = @import("../users/fats.zig");
const fp = @import("../users/fats_page.zig");
const features = @import("../users/features.zig");
const users = @import("../users/root.zig");

pub const path = "/fleets";
pub const join_path = "/fleets/join";
/// Where every form of the page posts.
pub const do_path = "/fleets/do";
pub const name_size_max = fats.name_size_max;
/// Hex digits of a join link's key: 32 random bytes.
pub const key_hex_size: u32 = fats.key_hash_size * 2;

const Job = fp.Job;

/// Bytes a page may take: the head, each character's line at its longest, each record's.
pub const page_size_max: u32 = 4 * 1024 + fp.characters_max * character_size_max + fp.records_max * record_size_max;
const character_size_max: u32 = 768;
const record_size_max: u32 = 1024;
pub const notice_size_max: u32 = 4 * 1024;

comptime {
    assert(page_size_max <= constants.login_characters_page_size_max);
    assert(fats.key_hash_size == 32);
}

// ---- The form ----------------------------------------------------------------------------

pub const Do = enum(u8) { record, link, remove_person, remove_record, join, commander };

/// What the admin person page's commander form asks (src/admin/user_pages.zig).
pub const Change = enum(u8) { give, take };

pub const Form = struct {
    do: Do,
    character_id: u32 = 0,
    confirm: bool = false,
    record_id: u64 = 0,
    /// The person whose fleet commander permission changes, and whether it is given.
    user_id: u64 = 0,
    give: bool = false,
    text_len: u8 = 0,
    /// The fleet's name, or the character's name to take off.
    text: [fats.name_size_max]u8 = undefined,
    key: [fats.key_hash_size]u8 = undefined,

    pub fn textSlice(f: *const Form) []const u8 {
        assert(f.text_len <= f.text.len);
        assert(f.do == .record or f.do == .link or f.do == .remove_person);
        return f.text[0..f.text_len];
    }
};

pub const FormError = forms.FormError || error{
    /// A fleet's name that is empty, too long or holds a control byte.
    NameInvalid,
    /// A join key that isn't 64 hex digits.
    KeyInvalid,
};

/// The form `body` holds: `do`, then the fields that form names. Others are ignored.
pub fn parseForm(body: []const u8) FormError!Form {
    assert(body.len <= constants.http_request_size_max);
    var result: Form = .{ .do = try forms.choiceField(Do, body, "do") };
    switch (result.do) {
        .record => {
            const id = try forms.idField(body, "character");
            if (id > std.math.maxInt(u32)) return error.IdInvalid;
            result.character_id = @intCast(id);
            result.confirm = (form.value(body, "confirm") catch return error.FieldInvalid) != null;
            try nameField(body, "name", &result);
        },
        .link => try nameField(body, "name", &result),
        .remove_person => {
            result.record_id = try forms.idField(body, "record");
            try nameField(body, "character_name", &result);
            _ = users.decodeName(result.textSlice()) catch return error.PersonNameInvalid;
        },
        .remove_record => result.record_id = try forms.idField(body, "record"),
        .join => result.key = try keyOf((form.value(body, "key") catch return error.FieldInvalid) orelse return error.FieldInvalid),
        .commander => {
            result.user_id = try forms.idField(body, "user");
            result.give = try forms.choiceField(Change, body, "change") == .give;
        },
    }
    assert(result.do != .record or result.character_id > 0);
    assert(result.do != .remove_person or result.record_id > 0);
    return result;
}

fn nameField(body: []const u8, comptime name: []const u8, out: *Form) FormError!void {
    assert(out.text_len == 0);
    var buffer: [fats.name_size_max * 2]u8 = undefined;
    const raw = std.mem.trim(u8, try forms.textField(body, name, &buffer), " ");
    if (raw.len == 0 or raw.len > fats.name_size_max) return error.NameInvalid;
    if (!std.unicode.utf8ValidateSlice(raw)) return error.NameInvalid;
    for (raw) |byte| if (byte < 0x20 or byte == 0x7f) return error.NameInvalid;
    @memcpy(out.text[0..raw.len], raw);
    out.text_len = @intCast(raw.len);
    assert(out.text_len >= 1);
}

/// A join key from its 64 hex digits.
pub fn keyOf(hex: []const u8) error{KeyInvalid}![fats.key_hash_size]u8 {
    if (hex.len != key_hex_size) return error.KeyInvalid;
    var key: [fats.key_hash_size]u8 = undefined;
    const decoded = std.fmt.hexToBytes(&key, hex) catch return error.KeyInvalid;
    assert(decoded.len == key.len);
    assert(hex.len == 2 * key.len);
    return key;
}

/// The hash a link's key is kept as.
pub fn keyHash(key: *const [fats.key_hash_size]u8) [fats.key_hash_size]u8 {
    var hash: [fats.key_hash_size]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &hash, .{});
    assert(hash.len == key.len);
    assert(!std.mem.eql(u8, &hash, key));
    return hash;
}

/// What a commander form came to.
pub const Said = enum(u8) { given, taken, already, not_admin };

/// What a fleets page form did, in the words its page says.
pub const Notice = union(enum) {
    /// The ask is in: the page says how it went in a moment.
    asked,
    not_commander,
    not_yours,
    no_access,
    link_made: [fats.key_hash_size]u8,
    taken_off,
    not_on_record,
    removed,
    not_allowed,
    joined,
    already_joined,
    link_dead,
    /// The commander form (`Do.commander`): what changed for person `user`.
    commander: struct { user: u64, said: Said },
    /// The read job's queue is full: the ask waits, but nothing reads it yet.
    busy,
};

// ---- Words -------------------------------------------------------------------------------

fn head(comptime title: []const u8) []const u8 {
    return "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" ++
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++
        html.layout.style_link ++ "<title>" ++ title ++ " - Coalition Connection</title>\n</head>\n<body>\n" ++
        html.layout.nav ++ "<h1>" ++ title ++ "</h1>\n";
}

const page_head = html.markup(head("Fleets"));
const too_long = html.markup(head("Fleets") ++ "<p>This page has more to show than it can hold.</p>\n</body>\n</html>\n");
const body_end = html.markup("</body>\n</html>\n");
const not_commander = html.markup(
    \\<p>Recording fleets is for fleet commanders. An admin gives the permission on your
    \\page in the admin space.</p>
    \\
);
const record_start = html.markup(
    \\<h2>Record a fleet</h2>
    \\<p>Pick the character that is the fleet's boss and name the fleet. The app asks EVE once
    \\who is in it, and counts each person once.</p>
    \\<form method="post" action="/fleets/do"><input type="hidden" name="do" value="record">
    \\<p><label>Boss <select name="character">
    \\
);
const option_start = html.markup("<option");
const option_end = html.markup("</option>\n");
const record_end = html.markup(
    \\</select></label>
    \\<label>Fleet name <input name="name" maxlength="64" required></label>
    \\<button type="submit">Record</button></p></form>
    \\
);
const no_boss = html.markup("<p>None of your characters has fleet access yet: grant it to one below.</p>\n");
const characters_start = html.markup("<h2>Your characters</h2>\n<ul>\n");
const item_start = html.markup("<li>");
const item_end = html.markup("</li>\n");
const list_end = html.markup("</ul>\n");
const grant_start = html.markup(std.fmt.comptimePrint(
    " <form method=\"get\" action=\"/login\"><input type=\"hidden\" name=\"features\" value=\"{d}\"><input type=\"hidden\" name=\"scopes\"",
    .{@as(u64, 1) << features.fleet_feature},
));
const grant_end = html.markup("> <button type=\"submit\">Grant fleet access</button> (log in with this character on EVE's page)</form>");
const confirm_start = html.markup(
    " <form method=\"post\" action=\"/fleets/do\"><input type=\"hidden\" name=\"do\" value=\"record\"><input type=\"hidden\" name=\"confirm\" value=\"1\"><input type=\"hidden\" name=\"character\"",
);
const confirm_middle = html.markup("><label>Fleet name <input name=\"name\" maxlength=\"64\" required></label> <button type=\"submit\">Record it again</button></form>");
const link_form = html.markup(
    \\<h2>When the fleet can't be read</h2>
    \\<p>Make a link that works for 20 minutes. Each signed-in pilot who opens it and presses its
    \\button is counted once; opening it alone counts nobody.</p>
    \\<form method="post" action="/fleets/do"><input type="hidden" name="do" value="link">
    \\<p><label>Fleet name <input name="name" maxlength="64" required></label>
    \\<button type="submit">Make a link</button></p></form>
    \\
);
const records_start = html.markup("<h2>Recent records</h2>\n");
const no_records = html.markup("<p>None yet.</p>\n");
const record_item_start = html.markup("<h3>");
const record_item_end = html.markup("</h3>\n<p>");
const people_end = html.markup(" people counted");
const unknown_start = html.markup(", and ");
const unknown_end = html.markup(" characters the app doesn't know, whose IDs aren't kept");
const off_start = html.markup(".</p>\n<form method=\"post\" action=\"/fleets/do\"><input type=\"hidden\" name=\"do\" value=\"remove_person\"><input type=\"hidden\" name=\"record\"");
const off_end = html.markup("><label>Take off the person with the character <input name=\"character_name\" maxlength=\"37\" required></label> <button type=\"submit\">Take off</button></form>\n");
const remove_start = html.markup("<form method=\"post\" action=\"/fleets/do\"><input type=\"hidden\" name=\"do\" value=\"remove_record\"><input type=\"hidden\" name=\"record\"");
const remove_end = html.markup("><button type=\"submit\">Remove this record</button></form>\n");
const back = html.markup("<p><a href=\"/fleets\">Back to fleets</a></p>\n");
// Their page opens as the admin pages open a person's: a button that names them.
const back_person = html.markup("<form method=\"get\" action=\"/admin/user\"><button type=\"submit\" name=\"id\"");
const back_person_end = html.markup(">Back to their page</button></form>\n");

fn askText(character: *const fp.Character, now: i64) []const u8 {
    assert(character.id >= 1);
    assert(now >= 0);
    if (!character.granted) return "no fleet access yet";
    if (character.waiting) {
        return if (now - character.asked_at <= fats.ask_wait_s) "asking EVE now: look again in a moment" else "EVE didn't answer; try again, or make a link";
    }
    const outcome = character.outcome orelse return "ready";
    return switch (outcome) {
        .recorded => "recorded",
        .repeat => "this fleet was recorded less than 30 minutes ago; record it again only if it is a new fleet",
        .not_in_fleet => "EVE says this character is in no fleet",
        .not_boss => "this character isn't the fleet's boss: only the boss can read who is in it",
        .no_answer => "EVE didn't answer; try again, or make a link",
        .no_access => "EVE refused this character's fleet access: grant it again, or make a link",
    };
}

// ---- The page ----------------------------------------------------------------------------

/// Renders the page from the ended read, at Unix second `now`.
pub fn render(buffer: []u8, job: *const Job, now: i64) []const u8 {
    assert(buffer.len >= page_size_max);
    assert(job.done and job.failure == null and job.action == .page);
    const written = write(buffer, job, now) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn write(buffer: []u8, job: *const Job, now: i64) html.render.Error![]const u8 {
    assert(job.characters_count <= fp.characters_max);
    assert(job.records_count <= fp.records_max);
    var writer: html.Writer = .init(buffer);
    try writer.raw(page_head);
    if (!job.commander) {
        try writer.raw(not_commander);
        try writer.raw(body_end);
        return writer.written();
    }
    try writeRecordForm(&writer, job);
    try writer.raw(characters_start);
    for (job.charactersSlice()) |*character| try writeCharacter(&writer, character, now);
    try writer.raw(list_end);
    try writer.raw(link_form);
    try writer.raw(records_start);
    if (job.records_count == 0) try writer.raw(no_records);
    for (job.recordsSlice()) |*record| try writeRecord(&writer, record);
    try writer.raw(body_end);
    return writer.written();
}

fn writeRecordForm(writer: *html.Writer, job: *const Job) html.render.Error!void {
    assert(job.commander);
    var bosses: u32 = 0;
    for (job.charactersSlice()) |*character| bosses += @intFromBool(character.granted);
    assert(bosses <= job.characters_count);
    if (bosses == 0) return writer.raw(no_boss);
    try writer.raw(record_start);
    for (job.charactersSlice()) |*character| {
        if (!character.granted) continue;
        var digits: [20]u8 = undefined;
        try writer.raw(option_start);
        try writer.attribute("value", digitsOf(&digits, character.id));
        try writer.raw(html.markup(">"));
        try writer.text(character.nameSlice());
        try writer.raw(option_end);
    }
    try writer.raw(record_end);
}

fn writeCharacter(writer: *html.Writer, character: *const fp.Character, now: i64) html.render.Error!void {
    assert(character.name_len >= 1);
    assert(!character.granted or character.scopes != null);
    var digits: [20]u8 = undefined;
    try writer.raw(item_start);
    try writer.text(character.nameSlice());
    try writer.text(": ");
    try writer.text(askText(character, now));
    if (!character.granted) {
        try writer.raw(grant_start);
        try writer.attribute("value", digitsOf(&digits, character.scopes orelse 0));
        try writer.raw(grant_end);
    } else if (character.outcome == .repeat and !character.waiting) {
        try writer.raw(confirm_start);
        try writer.attribute("value", digitsOf(&digits, character.id));
        try writer.raw(confirm_middle);
    }
    try writer.raw(item_end);
}

fn writeRecord(writer: *html.Writer, record: *const fp.Record) html.render.Error!void {
    assert(record.id >= 1);
    assert(record.people <= fats.members_max);
    var digits: [20]u8 = undefined;
    try writer.raw(record_item_start);
    try writer.text(record.nameSlice());
    try writer.text(", ");
    try writeTime(writer, record.recorded_at);
    try writer.raw(record_item_end);
    try writer.text(digitsOf(&digits, record.people));
    try writer.raw(people_end);
    if (record.unknown > 0) {
        try writer.raw(unknown_start);
        try writer.text(digitsOf(&digits, record.unknown));
        try writer.raw(unknown_end);
    }
    const id = digitsOf(&digits, record.id);
    try writer.raw(off_start);
    try writer.attribute("value", id);
    try writer.raw(off_end);
    try writer.raw(remove_start);
    try writer.attribute("value", id);
    try writer.raw(remove_end);
}

/// `value` in decimal, in `buffer`.
fn digitsOf(buffer: *[20]u8, value: u64) []const u8 {
    // The longest u64 fits the buffer.
    comptime assert(std.fmt.count("{d}", .{std.math.maxInt(u64)}) <= 20);
    const printed = std.fmt.bufPrint(buffer, "{d}", .{value}) catch unreachable;
    assert(printed.len >= 1);
    return printed;
}

/// `key` in hex, in `buffer`.
fn hexOf(buffer: *[key_hex_size]u8, key: *const [fats.key_hash_size]u8) []const u8 {
    // Two digits a byte fill the buffer exactly.
    comptime assert(2 * fats.key_hash_size <= key_hex_size);
    const printed = std.fmt.bufPrint(buffer, "{x}", .{key}) catch unreachable;
    assert(printed.len == key_hex_size);
    return printed;
}

/// "YYYY-MM-DD HH:MM EVE time" for Unix second `time`.
pub fn writeTime(writer: *html.Writer, time: i64) html.render.Error!void {
    assert(time >= 0);
    const days = @divFloor(time, 86_400);
    const minute: u32 = @intCast(@divFloor(@mod(time, 86_400), 60));
    var date: [10]u8 = undefined;
    const civil_date = civil.civilFromDays(days);
    if (civil_date.year > 9999) return writer.text("a date past 9999");
    civil.writeDate(&date, civil_date);
    var clock: [5]u8 = undefined;
    civil.writeClock(&clock, minute);
    try writer.text(&date);
    try writer.text(" ");
    try writer.text(&clock);
    try writer.text(" EVE time");
    assert(minute < 24 * 60);
}

// ---- Notices and the join page -----------------------------------------------------------

const notice_head = html.markup(head("Fleets"));
const join_start = html.markup(head("Join a fleet") ++
    "<p>Press the button to be counted in this fleet. Only you are counted, once.</p>\n" ++
    "<form method=\"post\" action=\"/fleets/do\"><input type=\"hidden\" name=\"do\" value=\"join\"><input type=\"hidden\" name=\"key\"");
const join_end = html.markup("><button type=\"submit\">Count me in</button></form>\n");
const link_start = html.markup("<p>The link works for 20 minutes. Share it in fleet chat: <code>");
const link_end = html.markup("</code></p>\n");

/// Bytes of a notice's sentence, escaped, at most.
const sentence_size_max: u32 = 256;

fn noticeText(notice: *const Notice) []const u8 {
    const result: []const u8 = switch (notice.*) {
        .asked => "Asked EVE who is in the fleet. Look again in a moment.",
        .busy => "The app is busy reading other characters. Look again in a minute; the ask waits two minutes.",
        .not_commander => "Recording fleets is for fleet commanders.",
        .not_yours => "That character isn't one of yours.",
        .no_access => "That character has no fleet access yet: grant it on the fleets page first.",
        .link_made => "The record is made. Pilots count themselves through its link.",
        .taken_off => "They were taken off the record.",
        .not_on_record => "Nobody with a character of that name is on the record, or it isn't yours to change.",
        .removed => "The record is removed.",
        .not_allowed => "That record isn't yours to change, or it is gone.",
        .joined => "You were counted in the fleet.",
        .already_joined => "You were counted in this fleet already.",
        .link_dead => "That link doesn't work: it is past its 20 minutes, or it was never made.",
        .commander => |c| switch (c.said) {
            .given => "They may record fleets now.",
            .taken => "They may no longer record fleets.",
            .already => "It was so already, so nothing changed.",
            .not_admin => "Only an admin may give or take the fleet commander permission.",
        },
    };
    assert(result.len > 0 and result.len * 2 <= sentence_size_max);
    assert(result[result.len - 1] == '.');
    return result;
}

/// Renders what a form did; a join's record name, when there is one, is `name`.
pub fn renderNotice(buffer: []u8, notice: *const Notice, name: []const u8) []const u8 {
    assert(buffer.len >= notice_size_max);
    assert(name.len <= fats.name_size_max);
    var writer: html.Writer = .init(buffer);
    // The head, the longest sentence, a name escaped at six bytes a byte, and a link fit.
    comptime assert(notice_head.trusted_bytes.len + sentence_size_max + fats.name_size_max * 6 + 16 + link_start.trusted_bytes.len +
        join_path.len + 5 + key_hex_size + link_end.trusted_bytes.len + back.trusted_bytes.len + body_end.trusted_bytes.len + 16 <= notice_size_max);
    writeNotice(&writer, notice, name) catch unreachable;
    return writer.written();
}

fn writeNotice(writer: *html.Writer, notice: *const Notice, name: []const u8) html.render.Error!void {
    assert(writer.len == 0);
    try writer.raw(notice_head);
    try writer.raw(html.markup("<p>"));
    try writer.text(noticeText(notice));
    if (name.len > 0) {
        try writer.text(" Fleet: ");
        try writer.text(name);
    }
    try writer.raw(html.markup("</p>\n"));
    if (notice.* == .link_made) {
        var hex: [key_hex_size]u8 = undefined;
        const encoded = hexOf(&hex, &notice.link_made);
        try writer.raw(link_start);
        try writer.text(join_path ++ "?key=");
        try writer.text(encoded);
        try writer.raw(link_end);
    }
    switch (notice.*) {
        .commander => |c| {
            var digits: [fits.decimalMax(u64)]u8 = undefined;
            comptime assert(fits.decimalMax(u64) <= digits.len);
            const id = std.fmt.bufPrint(&digits, "{d}", .{c.user}) catch unreachable;
            try writer.raw(back_person);
            try writer.attribute("value", id);
            try writer.raw(back_person_end);
        },
        else => try writer.raw(back),
    }
    try writer.raw(body_end);
    assert(writer.len > 0);
}

/// Renders the page a join link opens: a button that posts its key.
pub fn renderJoin(buffer: []u8, key: *const [fats.key_hash_size]u8) []const u8 {
    assert(buffer.len >= notice_size_max);
    var writer: html.Writer = .init(buffer);
    var hex: [key_hex_size]u8 = undefined;
    const encoded = hexOf(&hex, key);
    assert(encoded.len == key_hex_size);
    // The head, a key and the end fit `notice_size_max`.
    comptime assert(join_start.trusted_bytes.len + 16 + key_hex_size + join_end.trusted_bytes.len + back.trusted_bytes.len +
        body_end.trusted_bytes.len <= notice_size_max);
    writeJoin(&writer, encoded) catch unreachable;
    return writer.written();
}

fn writeJoin(writer: *html.Writer, encoded: []const u8) html.render.Error!void {
    assert(encoded.len == key_hex_size);
    assert(writer.len == 0);
    try writer.raw(join_start);
    try writer.attribute("value", encoded);
    try writer.raw(join_end);
    try writer.raw(back);
    try writer.raw(body_end);
}

/// The key a join link's target names (`/fleets/join?key=<hex>`), or null.
pub fn joinKey(target: []const u8) ?[fats.key_hash_size]u8 {
    const end = std.mem.findScalar(u8, target, '?') orelse return null;
    if (!std.mem.eql(u8, target[0..end], join_path)) return null;
    const value = (form.value(target[end + 1 ..], "key") catch return null) orelse return null;
    assert(value.len < target.len);
    return keyOf(value) catch null;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

fn testJob(job: *Job, commander: bool) void {
    job.init(5, "", 1_800_000_000, .page);
    job.done = true;
    job.commander = commander;
}

fn addCharacter(job: *Job, id: u32, name: []const u8, held: ?u64, outcome: ?fp.Outcome, waiting: bool, asked_at: i64) void {
    const character = &job.characters[job.characters_count];
    character.* = .{
        .id = id,
        .scopes = held,
        .granted = if (held) |mask| mask & fats.scope_bit != 0 else false,
        .outcome = outcome,
        .waiting = waiting,
        .asked_at = asked_at,
        .name_len = @intCast(name.len),
        .name = undefined,
    };
    @memcpy(character.name[0..name.len], name);
    job.characters_count += 1;
}

test "fleets page: a pilot who isn't a commander sees only who may record" {
    var job: Job = undefined;
    testJob(&job, false);
    var buffer: [page_size_max]u8 = undefined;
    const page = render(&buffer, &job, 1_800_000_000);
    try testing.expect(has(page, "Recording fleets is for fleet commanders"));
    try testing.expect(!has(page, "<form"));
}

test "fleets page: bosses go in the form, each ask reads in its own words, names are escaped" {
    var job: Job = undefined;
    testJob(&job, true);
    const now: i64 = 1_800_000_000;
    addCharacter(&job, 91000001, "Lead <One>", fats.scope_bit | 1, null, true, now - 30);
    addCharacter(&job, 91000002, "Lead Two", fats.scope_bit, null, true, now - 300);
    addCharacter(&job, 91000003, "Lead Three", fats.scope_bit, .repeat, false, now - 60);
    addCharacter(&job, 91000004, "Lead Four", 3, null, false, 0);
    addCharacter(&job, 91000005, "Lead Five", fats.scope_bit, .not_boss, false, now - 60);
    const record = &job.records[0];
    record.* = .{ .id = 17, .recorded_at = 1_767_225_600, .people = 240, .unknown = 12, .name_len = 7, .name = undefined };
    @memcpy(record.name[0..7], "Sunday&");
    job.records_count = 1;
    var buffer: [page_size_max]u8 = undefined;
    const page = render(&buffer, &job, now);
    try testing.expect(has(page, "<option value=\"91000001\">Lead &lt;One&gt;</option>"));
    try testing.expect(!has(page, "<option value=\"91000004\">"));
    try testing.expect(has(page, "Lead &lt;One&gt;: asking EVE now"));
    try testing.expect(has(page, "Lead Two: EVE didn&#39;t answer") or has(page, "Lead Two: EVE didn't answer"));
    try testing.expect(has(page, "name=\"confirm\" value=\"1\"><input type=\"hidden\" name=\"character\" value=\"91000003\">"));
    try testing.expect(has(page, "Lead Four: no fleet access yet <form method=\"get\" action=\"/login\"><input type=\"hidden\" name=\"features\" value=\"512\"><input type=\"hidden\" name=\"scopes\" value=\"3\">"));
    try testing.expect(has(page, "Lead Five: this character isn"));
    try testing.expect(has(page, "<h3>Sunday&amp;, 2026-01-01 00:00 EVE time</h3>"));
    try testing.expect(has(page, "240 people counted, and 12 characters the app doesn"));
    try testing.expect(has(page, "name=\"record\" value=\"17\">"));
    try testing.expect(!html.layout.formsNest(page));
}

test "fleets page: a commander with no boss is offered the grant, not the form" {
    var job: Job = undefined;
    testJob(&job, true);
    addCharacter(&job, 91000004, "Lead Four", null, null, false, 0);
    var buffer: [page_size_max]u8 = undefined;
    const page = render(&buffer, &job, 1_800_000_000);
    try testing.expect(has(page, "None of your characters has fleet access yet"));
    try testing.expect(!has(page, "<select"));
    try testing.expect(has(page, "name=\"scopes\" value=\"0\">"));
    try testing.expect(has(page, "None yet."));
}

test "fleets page: each form is read by name, and bad fields are refused" {
    const record = try parseForm("do=record&character=91000001&name=Home+defense");
    try testing.expectEqual(@as(u32, 91000001), record.character_id);
    try testing.expect(!record.confirm);
    try testing.expectEqualStrings("Home defense", record.textSlice());
    try testing.expect((try parseForm("do=record&character=7&name=x&confirm=1")).confirm);
    const off = try parseForm("do=remove_person&record=17&character_name=Pilot+400");
    try testing.expectEqual(@as(u64, 17), off.record_id);
    try testing.expectEqualStrings("Pilot 400", off.textSlice());
    try testing.expectEqual(@as(u64, 9), (try parseForm("do=remove_record&record=9")).record_id);
    const key = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
    const join = try parseForm("do=join&key=" ++ key);
    try testing.expectEqual(@as(u8, 0xff), join.key[15]);
    try testing.expectError(error.ChoiceInvalid, parseForm("do=nothing"));
    try testing.expectError(error.NameInvalid, parseForm("do=link&name=+++"));
    try testing.expectError(error.NameInvalid, parseForm("do=link&name=a%07b"));
    try testing.expectError(error.NameInvalid, parseForm("do=link&name=" ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"));
    try testing.expectError(error.IdInvalid, parseForm("do=record&character=4294967296&name=x"));
    try testing.expectError(error.KeyInvalid, parseForm("do=join&key=00"));
    try testing.expectError(error.KeyInvalid, parseForm("do=join&key=" ++ "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"));
    try testing.expectError(error.FieldInvalid, parseForm("do=remove_record"));
}

test "fleets page: a join link's page posts its key, and only the join path's key is read" {
    const key: [32]u8 = @splat(0xab);
    var buffer: [notice_size_max]u8 = undefined;
    const page = renderJoin(&buffer, &key);
    try testing.expect(has(page, "name=\"key\" value=\"" ++ "abababababababababababababababababababababababababababababababab" ++ "\">"));
    try testing.expect(!html.layout.formsNest(page));
    try testing.expectEqual(key, joinKey(join_path ++ "?key=" ++ "abababababababababababababababababababababababababababababababab").?);
    try testing.expect(joinKey("/fleets/joinx?key=" ++ "abababababababababababababababababababababababababababababababab") == null);
    try testing.expect(joinKey(join_path) == null);
    try testing.expect(!std.mem.eql(u8, &keyHash(&key), &key));
}

test "fleets page: a made link shows its path, and a join names its fleet escaped" {
    var buffer: [notice_size_max]u8 = undefined;
    const made: Notice = .{ .link_made = @splat(1) };
    try testing.expect(has(renderNotice(&buffer, &made, ""), "<code>/fleets/join?key=" ++ "0101010101010101010101010101010101010101010101010101010101010101" ++ "</code>"));
    const joined: Notice = .joined;
    try testing.expect(has(renderNotice(&buffer, &joined, "A<b>"), "You were counted in the fleet. Fleet: A&lt;b&gt;"));
}

test "fleets page: the commander form names a person and a change, and its notice leads back to them" {
    const give = try parseForm("do=commander&user=42&change=give");
    try testing.expectEqual(@as(u64, 42), give.user_id);
    try testing.expect(give.give);
    try testing.expect(!(try parseForm("do=commander&user=42&change=take")).give);
    try testing.expectError(error.ChoiceInvalid, parseForm("do=commander&user=42&change=keep"));
    try testing.expectError(error.FieldInvalid, parseForm("do=commander&change=give"));
    try testing.expectError(error.IdInvalid, parseForm("do=commander&user=0&change=give"));
    var buffer: [notice_size_max]u8 = undefined;
    const refused: Notice = .{ .commander = .{ .user = 42, .said = .not_admin } };
    const page = renderNotice(&buffer, &refused, "");
    try testing.expect(has(page, "Only an admin may give or take"));
    try testing.expect(has(page, "action=\"/admin/user\"><button type=\"submit\" name=\"id\" value=\"42\">Back to their page"));
    try testing.expect(!has(page, "Back to fleets"));
}
