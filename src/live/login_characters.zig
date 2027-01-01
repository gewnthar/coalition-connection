//! The characters page and its forms: the list, a choice of main, a removal and a
//! label. Their functions take the login (login.zig) as `self`.
//!
//!   `/characters` lists every character the session's user has (core 36, part 2): it reads
//!   the session for its user, then runs one Postgres job (src/users/list.zig) and writes
//!   the page from its rows: the main first, then the rest by name, A to Z, or Z to A with
//!   `?sort=desc`, each name escaped, with a link that adds a character by logging in with
//!   it. With no session it sends the browser home (303), clearing a cookie that names
//!   none. The list is held from the job's submission until its page is written, even
//!   when its wait ends first. Each character but the main has a button that posts it to
//!   `/characters/main`, and one beside a required "Confirm" box that posts it to
//!   `/characters/remove`. The main has neither: it can't be removed until another
//!   character is made main. Every character, the main too, has a form that posts its
//!   label to `/characters/label`, showing the label it has. After the main, the rows come
//!   grouped by label (users/list.zig), each group under a heading with its label, and the
//!   ones with none last, under "No label" once a labelled group came before; the sort
//!   orders the names in each group.
//!
//!   `/characters/main` takes only a POST, from those buttons, with the character in its
//!   form body (`character=<id>`). Like the logout it is refused 403 unless its Origin is
//!   the site's, then 400 when the body names no character ID. It reads the session for its
//!   user, runs one Postgres job (src/users/choose.zig) that makes the character the main
//!   when it is the user's (400 when it isn't, changing nothing), then writes the new
//!   main's name into the session, keeping its expiry (SET XX KEEPTTL), so every page shows
//!   it at once, and sends the browser to the characters page (303). A session that ended
//!   meanwhile stays ended, and the browser goes home with the cookie cleared. With no
//!   session it goes home, as the characters page does. The session's name is a copy:
//!   Postgres holds the main. The user's other sessions keep the old name until they end,
//!   and so does this one when the main is made but the rename never runs (the wait
//!   abandoned or timed out, or Valkey failing it, which answers 503 so a retry renames).
//!
//!   `/characters/remove` is the same but for its job: a POST from the characters page,
//!   refused 403 unless its Origin is the site's, then 400 unless the body names a
//!   character ID and carries the confirmation (`confirm=yes`, the box the browser makes
//!   the pilot tick). After the session's lookup, the job removes the character and its
//!   stored tokens when it is the user's and not their main (400 when it is the main,
//!   isn't theirs, or the user has no main, changing nothing), and the browser goes to the characters page (303).
//!   The session's name is the main's, which a removal never changes, so nothing is
//!   renamed.
//!
//!   Above the list, a form posts the pilot's chosen features (users/features.zig) to
//!   `/characters/features`: a checkbox for each, with its sentence and scope names, ticked
//!   when chosen. Each row then names every chosen feature as granted (its token holds all
//!   the feature's scopes) or needing a grant, with a Grant button when one needs it, and a
//!   Remove access button when the character holds a token. Grant and Add a character are
//!   the same login: `/login?features=<set>`, asking EVE for every chosen feature's scopes.
//!
//!   `/characters/features` is a POST from that form, refused 403 unless its Origin is the
//!   site's, then 400 unless every field is `feature=<number>` naming a feature the table
//!   has, once. After the session's lookup, the job makes them the person's choices, logging
//!   each one chosen or dropped, and the browser goes to the characters page (303).
//!   `/characters/access` is the same with `character=<id>`: the job deletes the
//!   character's token when it is the user's (400 when it isn't), logging the removal.
//!
//!   `/characters/label` is the same again: a POST from the characters page, refused 403
//!   unless its Origin is the site's, then 400 unless the body names a character ID and
//!   carries one `label` field that the label's rules take (users/label.zig: decoded from
//!   the form, outer spaces trimmed, at most 32 code points and 128 bytes, no control or
//!   bidirectional formatting character). After the session's lookup, the job sets the
//!   label when the character is the user's (400 when it isn't, changing nothing), and an
//!   empty one clears it; the browser goes to the characters page (303). Nothing is
//!   renamed.
//!
//!   `/training/add` and `/training/remove` are the same once more, posted from a thing's
//!   Build page, the industry overview or a character's plan (roadmap core 88): 400 unless
//!   the body names a character, and for an add a goal's kind, its thing and its skills
//!   (users/training.zig), for a remove a skill and a level. After the session's lookup
//!   the job changes the plan when the character is the user's and, for an add, the plan
//!   has room (400 otherwise, changing nothing); the browser goes to the character's My
//!   characters page (303), which shows the plan.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const session = @import("../sessions/session.zig");
const pg_driver = @import("../pg/driver.zig");
const choose_type = @import("../users/choose.zig");
const form = @import("form.zig");
const users = @import("../users/root.zig");
const html = @import("../html/root.zig");
const features = @import("../users/features.zig");
const training = @import("../users/training.zig");
const scopes = @import("../sso/scopes.zig");
const choices_max = constants.login_choices_max;
const list_timeout_ns = constants.postgres_query_timeout_ns;
const login = @import("login.zig");

const Wait = login.Wait;
const queryValue = login.queryValue;

/// One choice of main or removal, held from its job's submission until the driver hands its end back
/// and the login's next tick takes it, even when its wait has ended since.
pub const Choice = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    job: choose_type.Choose = undefined,
};

/// `/characters`: home at once when no session cookie names a session, or else the
/// session's lookup, for its user.
pub fn startCharacters(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .characters and wait.step == .free);
    const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
    const query = request.target[@min(end + 1, request.target.len)..];
    // Any other sort, or one named twice, is the default.
    const sort = queryValue(query, "sort") catch null;
    wait.descending = if (sort) |value| std.mem.eql(u8, value, "desc") else false;
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// `/characters/features`, posted with its ticked boxes, or `/characters/main`,
/// `/characters/remove`, `/characters/label` or `/characters/access`, posted with
/// `character=<id>` from the characters page (a removal with `confirm=yes` too, a
/// label with `label=<text>`): refused unless the Origin is the site's, 400 for a
/// character that can't be an ID, a removal not confirmed or a label the rules
/// refuse, home at once when no session cookie names a session, or else the
/// session's lookup, for its user.
pub fn startChoice(self: anytype, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
    const wait = &self.waits[index];
    assert(isChoice(wait.route));
    assert(wait.step == .free and wait.chosen == 0 and !wait.clear_session);
    if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
    if (wait.route == .choose_features) {
        // The ticked boxes, each "feature=<number>"; none ticked sends an empty body.
        wait.features = featuresOfForm(body) orelse return self.settle(wait, .refused);
        self.startUserLookup(index, request, now);
        return assert(wait.step == .looking_up or wait.step == .answered);
    }
    // The form's body, as a browser encodes it: "character=<digits>", and for a
    // removal "confirm=yes" from its required box.
    const text = (queryValue(body, "character") catch null) orelse return self.settle(wait, .refused);
    wait.chosen = characterOf(text) orelse return self.settle(wait, .refused);
    if (wait.route == .remove_character) {
        const confirm = (queryValue(body, "confirm") catch null) orelse return self.settle(wait, .refused);
        if (!std.mem.eql(u8, confirm, "yes")) return self.settle(wait, .refused);
    }
    if (wait.route == .label_character) {
        // The one field a pilot types: escapes allowed, decoded by the label's rules.
        const encoded = (form.value(body, "label") catch null) orelse return self.settle(wait, .refused);
        wait.label = users.label.fromForm(encoded) catch return self.settle(wait, .refused);
    }
    if (wait.route == .plan_add or wait.route == .plan_remove) {
        planForm(wait, body) catch return self.settle(wait, .refused);
    }
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// Whether `route` is one of the characters page's forms, or a training plan's, which
/// `startChoice` takes.
fn isChoice(route: login.Route) bool {
    return route == .choose_main or route == .remove_character or route == .label_character or
        route == .choose_features or route == .remove_access or route == .plan_add or route == .plan_remove;
}

/// A training plan form's fields, read into the wait: for an add,
/// `type=<thing, 0 for slots>` and `goal=<kind 1 to 6>_<skill>-<level>.…` (the button's
/// value, src/live/training_page.zig); for a remove, `skill` and `level`. Then the page the
/// browser goes to after. The character is read already.
pub fn planForm(wait: *login.Wait, body: []const u8) training.Error!void {
    assert(wait.route == .plan_add or wait.route == .plan_remove);
    assert(wait.chosen > 0);
    if (wait.chosen > training.id_max) return error.ValueInvalid;
    if (wait.route == .plan_add) {
        var decoded: [constants.http_request_size_max]u8 = undefined;
        const goal = form.decode(try planField(body, "goal"), &decoded) catch return error.ValueInvalid;
        if (goal.len < 3 or goal[1] != '_') return error.ValueInvalid;
        const kind = try training.digitsOf(goal[0..1], training.kind_max);
        if (kind == 0) return error.ValueInvalid;
        wait.plan_ask = .{ .kind = @fromBackingInt(@intCast(kind)) };
        wait.plan_ask.type_id = try training.digitsOf(try planField(body, "type"), training.id_max);
        if ((wait.plan_ask.kind == .slots) != (wait.plan_ask.type_id == 0)) return error.ValueInvalid;
        try training.parseSeeds(goal[2..], &wait.plan_ask);
    } else {
        const skill = try training.digitsOf(try planField(body, "skill"), training.id_max);
        const level = try training.digitsOf(try planField(body, "level"), 5);
        if (skill == 0 or level == 0) return error.ValueInvalid;
        wait.plan_seed = .{ .skill = skill, .level = @intCast(level) };
    }
    var writer: std.Io.Writer = .fixed(&wait.plan_location);
    // "/my-characters/" and at most ten digits fill the buffer exactly.
    comptime assert(std.fmt.count("/my-characters/{d}", .{std.math.maxInt(u32)}) <= @sizeOf(@TypeOf(wait.plan_location)));
    writer.print("/my-characters/{d}", .{wait.chosen}) catch unreachable;
    wait.plan_location_len = @intCast(writer.end);
    assert(wait.plan_location_len > "/my-characters/".len);
}

/// One field of a training plan form, raw: missing or named twice is refused.
fn planField(body: []const u8, comptime name: []const u8) training.Error![]const u8 {
    assert(body.len <= constants.http_request_size_max);
    assert(name.len > 0);
    return (form.value(body, name) catch return error.ValueInvalid) orelse error.ValueInvalid;
}

/// The features form's body as a set: every field is "feature=<number>" naming a feature
/// the table has, each at most once. Null for any other body.
pub fn featuresOfForm(body: []const u8) ?features.Set {
    var set: features.Set = 0;
    if (body.len == 0) return set;
    var fields = std.mem.splitScalar(u8, body, '&');
    var count: u32 = 0;
    while (fields.next()) |field| : (count += 1) {
        assert(count <= body.len);
        const prefix = "feature=";
        if (!std.mem.startsWith(u8, field, prefix)) return null;
        const digits = field[prefix.len..];
        if (digits.len == 0 or digits.len > 2) return null;
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
        const id = std.fmt.parseUnsigned(u8, digits, 10) catch return null;
        const feature = features.byId(id) catch return null;
        const bit = @as(features.Set, 1) << feature.id;
        if ((set & bit) != 0) return null;
        set |= bit;
    }
    assert(set & ~features.known == 0);
    assert(@popCount(set) == count);
    return set;
}

/// Submits the job that makes the wait's character its user's main, removes it, labels
/// it or removes its token, or that sets the user's features.
pub fn startChoosing(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.user != 0 and (wait.chosen != 0) == (wait.route != .choose_features));
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.choices, 0..) |choice, at| {
        if (choice.tag == null) break at;
    } else return self.finish(index, .unavailable);
    const choice = &self.choices[slot];
    // A plan's goal is set up in place: it is too large to copy.
    if (wait.route == .plan_add) choice.job.initPlanAdd(wait.user, @intCast(wait.chosen), &wait.plan_ask) else choice.job = switch (wait.route) {
        .choose_main => .init(.make_main, wait.user, wait.chosen),
        .remove_character => .init(.remove, wait.user, wait.chosen),
        .label_character => .initLabel(wait.user, wait.chosen, &wait.label),
        .remove_access => .init(.remove_access, wait.user, wait.chosen),
        .plan_remove => .initPlanRemove(wait.user, @intCast(wait.chosen), wait.plan_seed),
        .choose_features => .initFeatures(wait.user, wait.features),
        else => unreachable, // onUserLookup starts a choice only for these.
    };
    const tag = self.nextTag(index);
    storage.submitTimed(tag, choice.job.exchange(), now, list_timeout_ns) catch |err| switch (err) {
        error.QueueFull => return self.finish(index, .unavailable),
    };
    choice.tag = tag;
    wait.step = .choosing;
    wait.tag = tag;
    assert(choice.ended == null);
}

/// Hands the end of the choice in `slot` to its wait, if it still waits: the session
/// renamed for the new main, the characters page after a removal or a label, a
/// refusal for a character the statement couldn't act on, or a retry.
pub fn onChosen(self: anytype, slot: usize, now: u64) void {
    const choice = &self.choices[slot];
    const tag = choice.tag.?;
    const ended_well = if (choice.ended.?) |_| choice.job.failure == null else |_| false;
    if (choice.ended.?) |_| assert(choice.job.done or choice.job.failure != null) else |_| {}
    const job = choice.job;
    choice.* = .{};
    const index = self.waitOf(tag) orelse return;
    const wait = &self.waits[index];
    assert(wait.step == .choosing);
    assert(isChoice(wait.route));
    wait.tag = 0;
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) return self.finish(index, .unavailable);
    // A character that isn't the user's, or for a removal their main: nothing changed.
    // Features chosen by a user with no main: there is no page to go back to.
    if (!job.chosen()) return self.finish(index, .refused);
    assert((job.action == .remove_access) == (wait.route == .remove_access));
    assert((job.action == .set_features) == (wait.route == .choose_features));
    assert((job.action == .remove) == (wait.route == .remove_character));
    assert((job.action == .set_label) == (wait.route == .label_character));
    // A training plan's form goes to the plan, on its character's page.
    if (job.action == .plan_add or job.action == .plan_remove) return self.finish(index, .see_plan);
    // A removal or a label leaves the main, and so the session's name, as it was.
    if (job.action != .make_main) return self.finish(index, .see_characters);
    const name = job.nameSlice();
    const command = session.rename(wait.key[0..session.key_len], wait.user, name, &wait.value_text);
    self.send(index, .renaming, command, now);
    if (wait.step == .answered) self.queue(index);
}

/// Renders the characters page for the wait from the list it holds, with its headers.
pub fn charactersPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .characters and count.* == 1);
    const listing = &self.lists[wait.listing.?];
    assert(listing.owned and listing.tag == null);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    const buffer = self.characters_buffer[0..characters_page_size_max];
    // The page's fixed parts and every row at its longest fit (`characters_page_size_max`).
    comptime assert(characters_page_size_max <= login.pages_buffer_size);
    assert(self.characters_buffer.len == login.pages_buffer_size);
    const written = renderCharacters(buffer, listing.job.listed(), listing.job.features, wait.descending) catch unreachable;
    assert(written.len > 0 and written.ptr == self.characters_buffer.ptr);
    return written;
}

const characters_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Your characters - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Your characters</h1>
    \\
);
const characters_sort_descending = html.markup(
    \\<p><a href="/characters?sort=desc">Sort Z to A</a></p>
    \\
);
const characters_sort_ascending = html.markup(
    \\<p><a href="/characters">Sort A to Z</a></p>
    \\
);
const characters_none = html.markup(
    \\<p>No characters yet.</p>
    \\
);
const characters_list_start = html.markup("<ul>\n");
const characters_main_start = html.markup("<li><strong>");
const characters_main_end = html.markup("</strong> (main)");
const characters_alt_start = html.markup("<li>");
const characters_choose_start = html.markup(" <form method=\"post\" action=\"/characters/main\"><button type=\"submit\" name=\"character\"");
const characters_choose_end = html.markup(">Make main</button></form>");
const characters_remove_start = html.markup(" <form method=\"post\" action=\"/characters/remove\">" ++
    "<label><input type=\"checkbox\" name=\"confirm\" value=\"yes\" required> Confirm</label> " ++
    "<button type=\"submit\" name=\"character\"");
const characters_remove_end = html.markup(">Remove</button></form>");
const characters_label_start = html.markup(" <form method=\"post\" action=\"/characters/label\">" ++
    "<input type=\"hidden\" name=\"character\"");
// No maxlength: a browser counts it in UTF-16 units, not the code points the rules count.
const characters_label_middle = html.markup("><input name=\"label\" aria-label=\"Account label\"");
const characters_label_end = html.markup("> <button type=\"submit\">Set label</button></form>");
const characters_row_end = html.markup("</li>\n");
/// A label group's heading, written before its first row after the main.
const characters_group_start = html.markup("<li><h2>");
const characters_group_end = html.markup("</h2></li>\n");
/// The heading of the group with no label, once a labelled group came before it.
const characters_group_none = html.markup("<li><h2>No label</h2></li>\n");
/// Digits in the largest character ID, an int8 above zero.
const character_digits_max: u32 = 19;
/// The most bytes a character ID takes written out: its type's, not just a valid one's.
const character_text_max: u32 = fits.decimalMax(u64);
const characters_list_end = html.markup("</ul>\n");
const characters_add_plain = html.markup(
    \\<p><a href="/login">Add a character</a>: log in with it while logged in here.</p>
    \\
);
/// Adding a character with features chosen asks EVE for their scopes: a GET form, so the
/// set rides in the login's query.
const characters_add_start = html.markup("<form method=\"get\" action=\"/login\"><input type=\"hidden\" name=\"features\"");
const characters_add_end = html.markup("> <button type=\"submit\">Add a character</button>: log in with it while logged in here, " ++
    "and grant it what your chosen features read.</form>\n");
const characters_end = html.markup(
    \\<p>Remove access deletes the character's token here. To take access back at EVE too, sign in to
    \\your EVE Online account management on EVE's own site and revoke this app under its third-party
    \\applications.</p>
    \\<p><a href="/privacy">What the app reads and keeps</a> · <a href="/">Home</a></p>
    \\</body>
    \\</html>
    \\
);
/// The features form: a checkbox for each feature, none ticked at first, with its
/// sentence and its scope names.
const features_start = html.markup(
    \\<h2>What the app may read</h2>
    \\<p>Nothing is read from EVE for a feature until you tick it here and grant it to a character.
    \\Unticking one stops its reads for every character at once.</p>
    \\<form method="post" action="/characters/features">
    \\
);
const features_end = html.markup("<p><button type=\"submit\">Save choices</button></p></form>\n");
/// Each feature's checkbox line, ticked and not.
const feature_lines: [features.all.len][2]html.render.Markup = lines: {
    var lines: [features.all.len][2]html.render.Markup = undefined;
    for (features.all, 0..) |feature, index| {
        var names: [scopes.all.len][]const u8 = undefined;
        var listed: []const u8 = "";
        for (scopes.names(feature.scopes, &names), 0..) |name, at| listed = listed ++ (if (at == 0) "" else ", ") ++ name;
        for ([_][]const u8{ "", " checked" }, 0..) |checked, state| {
            lines[index][state] = html.markup(std.fmt.comptimePrint(
                "<p><label><input type=\"checkbox\" name=\"feature\" value=\"{d}\"{s}> <strong>{s}</strong></label>: {s} " ++
                    "Scopes: <code>{s}</code></p>\n",
                .{ feature.id, checked, feature.name, feature.reads, listed },
            ));
        }
    }
    break :lines lines;
};
const features_size_max: u32 = size: {
    var size: u32 = features_start.trusted_bytes.len + features_end.trusted_bytes.len;
    for (feature_lines) |pair| size += pair[1].trusted_bytes.len;
    break :size size;
};
/// A chosen feature's state on a character's row.
const access_granted_end = html.markup(": granted</span>");
const access_needed_end = html.markup(": needs a grant</span>");
const access_start = html.markup(" <span>");
const access_grant_start = html.markup(" <form method=\"get\" action=\"/login\"><input type=\"hidden\" name=\"features\"");
const access_grant_scopes = html.markup("><input type=\"hidden\" name=\"scopes\"");
const access_grant_end = html.markup("> <button type=\"submit\">Grant</button> (log in with this character on EVE's page)</form>");
const access_remove_start = html.markup(" <form method=\"post\" action=\"/characters/access\"><button type=\"submit\" name=\"character\"");
const access_remove_end = html.markup(">Remove access</button></form>");
/// The access part of a row at its longest: every feature's state, the grant form with
/// the longest set, and the removal form with the longest ID.
const access_size_max: u32 = size: {
    var size: u32 = access_grant_start.trusted_bytes.len + access_grant_end.trusted_bytes.len +
        access_remove_start.trusted_bytes.len + access_remove_end.trusted_bytes.len + 3 * (" value=\"\"".len + character_text_max) +
        access_grant_scopes.trusted_bytes.len;
    for (features.all) |feature| size += access_start.trusted_bytes.len + feature.name.len + access_needed_end.trusted_bytes.len;
    break :size size;
};
/// A label written into a page at its longest. Only ASCII bytes are escaped, each to at
/// most `escape_expansion_max` bytes, and every other code point takes 2 to 4 bytes, left
/// as they are. With `a` ASCII code points of at most `code_points_max`, the rest come to
/// at most 4 * (code_points_max - a) bytes, so the label writes at most
/// 6a + 4 * (code_points_max - a) bytes: at most `code_points_max` escaped at the longest,
/// which also covers `size_max` unescaped.
const label_escaped_max: u32 = users.label.code_points_max * html.render.escape_expansion_max;

comptime {
    // The bound above: no byte past ASCII is escaped, and a label's bytes fit it unescaped.
    for (0x80..0x100) |byte| assert(html.render.escapedLength(&.{@as(u8, @intCast(byte))}) == 1);
    assert(html.render.escape_expansion_max >= 4);
    assert(users.label.size_max <= label_escaped_max);
}
/// The label form at its longest: the longest ID and the longest label.
const characters_label_size_max: u32 = characters_label_start.trusted_bytes.len +
    characters_label_middle.trusted_bytes.len + characters_label_end.trusted_bytes.len +
    2 * " value=\"\"".len + character_text_max + label_escaped_max;
/// The longest group heading: the longest label, escaped.
const characters_group_size_max: u32 = @max(
    characters_group_start.trusted_bytes.len + label_escaped_max + characters_group_end.trusted_bytes.len,
    characters_group_none.trusted_bytes.len,
);
/// The longest row: a heading of its own group, then an alt's markup with its three forms,
/// each with the longest ID, the longest label, and the longest name with every byte
/// escaped at its longest.
const characters_row_size_max: u32 = characters_group_size_max + characters_alt_start.trusted_bytes.len +
    users.name_size_max * html.render.escape_expansion_max +
    characters_choose_start.trusted_bytes.len + characters_choose_end.trusted_bytes.len +
    characters_remove_start.trusted_bytes.len + characters_remove_end.trusted_bytes.len +
    2 * (" value=\"\"".len + character_text_max) + characters_label_size_max +
    access_size_max + characters_row_end.trusted_bytes.len;

pub const characters_page_size_max: u32 = characters_start.trusted_bytes.len +
    @max(characters_sort_descending.trusted_bytes.len, characters_sort_ascending.trusted_bytes.len) +
    characters_list_start.trusted_bytes.len + users.characters_per_user_max * characters_row_size_max +
    characters_list_end.trusted_bytes.len + features_size_max +
    @max(characters_add_plain.trusted_bytes.len, characters_add_start.trusted_bytes.len + characters_add_end.trusted_bytes.len +
        " value=\"\"".len + character_text_max) + characters_end.trusted_bytes.len;

comptime {
    // The main's row, which has no heading of its own, is never longer than an alt's.
    assert(characters_main_start.trusted_bytes.len + characters_main_end.trusted_bytes.len <=
        characters_alt_start.trusted_bytes.len + characters_choose_start.trusted_bytes.len + characters_choose_end.trusted_bytes.len +
            characters_remove_start.trusted_bytes.len + characters_remove_end.trusted_bytes.len);
    assert(std.math.maxInt(i64) < std.math.pow(u64, 10, character_digits_max));
    assert(characters_none.trusted_bytes.len <=
        characters_list_start.trusted_bytes.len + characters_list_end.trusted_bytes.len + characters_row_size_max);
    assert(characters_page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
}

/// Writes the characters page into `buffer`: each of `rows` in order, the main marked and
/// every other with buttons that make it the main or remove it, each with a form that sets
/// its label, the rows after the main under a heading per label group, every name and
/// label escaped, with a link that sorts the other way.
fn renderCharacters(buffer: []u8, rows: []const users.Listed, chosen: features.Set, descending: bool) html.render.Error![]const u8 {
    assert(buffer.len == characters_page_size_max);
    assert(rows.len <= users.characters_per_user_max);
    assert(chosen & ~features.known == 0);
    var writer: html.Writer = .init(buffer);
    try writer.raw(characters_start);
    try writer.raw(features_start);
    inline for (features.all, feature_lines) |feature, pair| {
        // A commanders' feature is offered on the fleets page; here it shows only once
        // ticked, so it can be unticked.
        if (chosen & (@as(features.Set, 1) << feature.id) != 0) {
            try writer.raw(pair[1]);
        } else if (!feature.commanders_only) try writer.raw(pair[0]);
    }
    try writer.raw(features_end);
    if (descending) try writer.raw(characters_sort_ascending) else try writer.raw(characters_sort_descending);
    if (rows.len == 0) {
        try writer.raw(characters_none);
    } else {
        try writer.raw(characters_list_start);
        for (rows, 0..) |*row, at| {
            const previous: ?*const users.Listed = if (at == 0 or rows[at - 1].main) null else &rows[at - 1];
            if (!row.main) try renderGroup(&writer, row, previous);
            try renderRow(&writer, row, chosen);
        }
        try writer.raw(characters_list_end);
    }
    var digits: [character_text_max]u8 = undefined;
    if (chosen == 0) {
        try writer.raw(characters_add_plain);
    } else {
        try writer.raw(characters_add_start);
        try writer.attribute("value", fits.print(&digits, "{d}", .{chosen}));
        try writer.raw(characters_add_end);
    }
    try writer.raw(characters_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

/// Writes the heading of `row`'s label group when it starts one: its label, or "No label"
/// when a labelled group came before. `previous` is the row before it, unless that was the
/// main or there was none. Rows come grouped (users/list.zig), those with no label last.
fn renderGroup(writer: *html.Writer, row: *const users.Listed, previous: ?*const users.Listed) html.render.Error!void {
    assert(!row.main);
    assert(previous == null or !previous.?.main);
    if (previous) |before| {
        if (before.label.eql(&row.label)) return;
    } else if (row.label.len == 0) return; // Every row after the main has no label.
    if (row.label.len == 0) return writer.raw(characters_group_none);
    try writer.raw(characters_group_start);
    try writer.text(row.label.slice());
    try writer.raw(characters_group_end);
}

/// Writes one row of the characters page: the main marked, or an alt with its buttons;
/// either with its label's form.
fn renderRow(writer: *html.Writer, row: *const users.Listed, chosen: features.Set) html.render.Error!void {
    assert(row.id > 0 and row.id <= std.math.maxInt(i64));
    assert(row.name_len > 0);
    var digits: [character_text_max]u8 = undefined;
    // Digits only: nothing in them for the writer to escape.
    const id = fits.print(&digits, "{d}", .{row.id});
    if (row.main) {
        try writer.raw(characters_main_start);
        try writer.text(row.nameSlice());
        try writer.raw(characters_main_end);
    } else {
        try writer.raw(characters_alt_start);
        try writer.text(row.nameSlice());
        try writer.raw(characters_choose_start);
        try writer.attribute("value", id);
        try writer.raw(characters_choose_end);
        try writer.raw(characters_remove_start);
        try writer.attribute("value", id);
        try writer.raw(characters_remove_end);
    }
    try writer.raw(characters_label_start);
    try writer.attribute("value", id);
    try writer.raw(characters_label_middle);
    try writer.attribute("value", row.label.slice());
    try writer.raw(characters_label_end);
    try renderAccess(writer, row, chosen, id);
    try writer.raw(characters_row_end);
}

/// Writes which chosen features a character has and which need a grant, a Grant button
/// when any does (the add-a-character login, asking for every chosen feature's scopes),
/// and a Remove access button when it holds a token.
fn renderAccess(writer: *html.Writer, row: *const users.Listed, chosen: features.Set, id: []const u8) html.render.Error!void {
    assert(chosen & ~features.known == 0);
    assert(row.scopes & ~scopes.known == 0);
    const has = features.covered(chosen, row.scopes);
    for (features.all) |feature| {
        const bit = @as(features.Set, 1) << feature.id;
        if ((chosen & bit) == 0) continue;
        try writer.raw(access_start);
        try writer.text(feature.name);
        if ((has & bit) != 0) try writer.raw(access_granted_end) else try writer.raw(access_needed_end);
    }
    if (has != chosen) {
        var digits: [character_text_max]u8 = undefined;
        try writer.raw(access_grant_start);
        try writer.attribute("value", fits.print(&digits, "{d}", .{chosen}));
        // The scopes the token holds already, asked for too, so the new token holds every
        // one of them and replaces it, whatever features were dropped since.
        if (row.scopes != 0) {
            try writer.raw(access_grant_scopes);
            try writer.attribute("value", fits.print(&digits, "{d}", .{row.scopes}));
        }
        try writer.raw(access_grant_end);
    }
    if (row.scopes != 0) {
        try writer.raw(access_remove_start);
        try writer.attribute("value", id);
        try writer.raw(access_remove_end);
    }
}

test "login: the longest labels write within the page's bound for one" {
    const longest = comptime [_][]const u8{
        repeatText("\"", 32),       repeatText("&", 32),                                 repeatText("\u{1F680}", 32),
        repeatText("\u{00E9}", 32), repeatText("\"", 16) ++ repeatText("\u{1F680}", 16),
    };
    for (longest) |text| {
        const label = try users.label.parse(text);
        try std.testing.expect(html.render.escapedLength(label.slice()) <= label_escaped_max);
    }
    try std.testing.expectEqual(@as(u64, label_escaped_max), html.render.escapedLength(comptime repeatText("\"", 32)));
}

/// `count` copies of `unit`, for tests.
fn repeatText(comptime unit: []const u8, comptime count: u32) []const u8 {
    comptime assert(count > 0);
    comptime assert(unit.len > 0);
    const result = comptime filled: {
        var bytes: [unit.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(bytes[index * unit.len ..][0..unit.len], unit);
        break :filled bytes;
    };
    return &result;
}

/// The character a choice of main names: an int8 above zero in plain decimal, with no sign
/// or leading zero; null for anything else. The query is the browser's: every check returns
/// null, never asserts.
fn characterOf(text: []const u8) ?u64 {
    assert(text.len <= constants.http_request_size_max);
    if (text.len == 0 or text.len > character_digits_max or text[0] == '0') return null;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
    const value = std.fmt.parseInt(u64, text, 10) catch return null;
    if (value > std.math.maxInt(i64)) return null;
    assert(value > 0);
    return value;
}

test "login: a choice of main names a character as plain decimal, an int8 above zero" {
    try std.testing.expectEqual(@as(?u64, 90000001), characterOf("90000001"));
    try std.testing.expectEqual(@as(?u64, 1), characterOf("1"));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(i64)), characterOf("9223372036854775807"));
    const refused = [_][]const u8{ "", "0", "01", "-1", "+1", "1a", " 1", "9223372036854775808", "99999999999999999999", "1.0" };
    for (refused) |text| try std.testing.expectEqual(@as(?u64, null), characterOf(text));
}

comptime {
    assert(@sizeOf(Choice) <= constants.login_choice_size_max);
    assert(choices_max > 0 and choices_max <= std.math.maxInt(u8));
}
