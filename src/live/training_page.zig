//! A character's training plan on its My characters page (roadmap core 88), and the
//! goal forms the Build and industry pages post to `/training/add`.
//!
//!   The plan lists each level still to train in an order the game can train it, each
//!   after everything it needs (src/users/training.zig), with the time it takes from the
//!   character's attributes and the skill points it lacks, what it was added for, a mark
//!   when the skill queue holds it already, and a button that takes it out with what needs
//!   it. Under it, the time in all and a text box to copy into a skill plan in the game.
//!   What is trained already is left out; when nothing is left the plan says so. A plan
//!   whose skills or attributes aren't read yet says why its times or levels may be off.
//!   No script: forms and a readonly textarea.

const std = @import("std");
const assert = std.debug.assert;
const fits = @import("../fits.zig");
const html = @import("../html/root.zig");
const mine_type = @import("../users/my_characters.zig");
const training = @import("../users/training.zig");
const parts = @import("../esi/character_parts.zig");

const Writer = html.Writer;
const Error = html.render.Error;
const Item = training.Item;

const plan_start = html.markup("<h2>Training plan</h2>\n");
const plan_none = html.markup("<p>No plan yet. Add one from a thing's page on <a href=\"/build\">Build</a>, or a slot skill on <a href=\"/industry\">Industry</a>.</p>\n");
const plan_done = html.markup("<p>Everything in the plan is trained.</p>\n");
const plan_skills_unread = html.markup("<p>Skills aren't read yet, so levels already trained may still show.</p>\n");
const plan_attributes_unread = html.markup("<p>Attributes aren't read yet: times show once they are.</p>\n");
const plan_unknown = html.markup("<p>Some skills aren't in the static data yet: their times show once it loads.</p>\n");
const plan_cap = html.markup(std.fmt.comptimePrint("<p>A plan holds at most {d} levels to train: an add past that changes nothing.</p>\n", .{training.levels_max}));
const plan_table = html.markup("<table>\n<thead><tr><th>Skill</th><th>Level</th><th>Time</th><th>For</th><th></th></tr></thead>\n<tbody>\n");
const plan_table_end = html.markup("</tbody>\n</table>\n");
const line_start = html.markup("<tr><td>");
const cell_next = html.markup("</td><td>");
const line_end = html.markup("</td></tr>\n");
const queued = html.markup(" <small>(in the queue)</small>");
const remove_start = html.markup("<form method=\"post\" action=\"/training/remove\"><input type=\"hidden\" name=\"character\"");
const remove_skill = html.markup("><input type=\"hidden\" name=\"skill\"");
const remove_level = html.markup("><input type=\"hidden\" name=\"level\"");
const remove_end = html.markup("><button type=\"submit\">Remove</button></form>");
const totals_start = html.markup("<p>");
const totals_end = html.markup(".</p>\n");
const import_start = html.markup("<h3>For the game</h3>\n<p>Copy this into a new skill plan in the game, one skill and level a line:</p>\n" ++
    "<textarea readonly rows=\"10\" cols=\"40\">");
const import_end = html.markup("</textarea>\n");

/// What the page knows besides the plan: whether the skills were read, so trained levels
/// can be left out.
pub const Known = struct { skills: bool };

/// Writes the plan section for the detail page's character.
pub fn writePlan(writer: *Writer, job: *const mine_type.Job, known: Known) Error!void {
    assert(job.count == 1 and job.plan_len <= training.levels_max);
    assert(writer.context == .text);
    try writer.raw(plan_start);
    const items = job.plan[0..job.plan_len];
    if (items.len == 0) return writer.raw(plan_none);
    if (!known.skills) try writer.raw(plan_skills_unread);
    var order: [training.levels_max]u8 = undefined;
    const sorted = training.order(items, &order);
    var left: u32 = 0;
    var unknown = false;
    var total: u64 = 0;
    for (sorted) |at| {
        const held = heldOf(job, items[at].skill);
        if (held.level >= items[at].level) continue;
        left += 1;
        if (training.secondsOf(&items[at], held, job.attributes)) |seconds| total += seconds else unknown = unknown or items[at].rank == 0;
    }
    if (left == 0) return writer.raw(plan_done);
    if (job.attributes == null) try writer.raw(plan_attributes_unread);
    if (unknown) try writer.raw(plan_unknown);
    try writer.raw(plan_table);
    for (sorted) |at| {
        const held = heldOf(job, items[at].skill);
        if (held.level >= items[at].level) continue;
        try writeLine(writer, &items[at], held, job);
    }
    try writer.raw(plan_table_end);
    try writer.raw(totals_start);
    try writeTotals(writer, left, if (job.attributes != null and !unknown) total else null);
    try writer.raw(totals_end);
    try writer.raw(plan_cap);
    try writeImport(writer, items, sorted, job);
}

/// What the character holds of `skill`: its trained level and points, and the highest
/// level the queue holds of it.
pub fn heldOf(job: *const mine_type.Job, skill: u32) training.Held {
    assert(job.skills_len <= mine_type.skills_max);
    assert(job.queue_len <= mine_type.queue_max);
    var held: training.Held = .{};
    for (job.skills[0..job.skills_len]) |*each| {
        if (each.id == skill) {
            held.level = each.trained;
            held.points = each.points;
        }
    }
    for (job.queue[0..job.queue_len]) |*entry| {
        if (entry.id == skill) held.queued = @max(held.queued, entry.level);
    }
    return held;
}

fn writeLine(writer: *Writer, item: *const Item, held: training.Held, job: *const mine_type.Job) Error!void {
    assert(item.level > held.level);
    assert(writer.context == .text);
    var number: [32]u8 = undefined;
    try writer.raw(line_start);
    try writeName(writer, &item.name, item.skill);
    if (held.queued >= item.level) try writer.raw(queued);
    try writer.raw(cell_next);
    try writer.text(fits.print(&number, "{d}", .{item.level}));
    try writer.raw(cell_next);
    if (training.secondsOf(item, held, job.attributes)) |seconds| try writeDuration(writer, seconds) else try writer.text("not known");
    try writer.raw(cell_next);
    try writeGoal(writer, item);
    try writer.raw(cell_next);
    try writer.raw(remove_start);
    try writer.attribute("value", fits.print(&number, "{d}", .{job.character}));
    try writer.raw(remove_skill);
    try writer.attribute("value", fits.print(&number, "{d}", .{item.skill}));
    try writer.raw(remove_level);
    try writer.attribute("value", fits.print(&number, "{d}", .{item.level}));
    try writer.raw(remove_end);
    try writer.raw(line_end);
}

fn writeName(writer: *Writer, name: *const training.Name, id: u32) Error!void {
    assert(writer.context == .text);
    assert(name.len <= training.name_size_max);
    if (name.len > 0) return writer.text(name.slice());
    var text: [24]u8 = undefined;
    try writer.text(fits.print(&text, "ID {d}", .{id}));
}

/// What the level was added for: the thing and the activity, or more slots.
fn writeGoal(writer: *Writer, item: *const Item) Error!void {
    assert(writer.context == .text);
    assert((item.goal_kind == .slots) == (item.goal_type == 0));
    if (item.goal_kind == .slots) return writer.text(item.goal_kind.words());
    try writer.text(item.goal_kind.words());
    try writer.text(" ");
    try writeName(writer, &item.goal_name, item.goal_type);
}

/// "3 levels, 2d 4h 10m in all", or without the time when a part of it isn't known.
fn writeTotals(writer: *Writer, left: u32, total: ?u64) Error!void {
    assert(left >= 1 and left <= training.levels_max);
    assert(writer.context == .text);
    var number: [24]u8 = undefined;
    try writer.text(fits.print(&number, "{d}", .{left}));
    try writer.text(if (left == 1) " level to train" else " levels to train");
    const seconds = total orelse return;
    try writer.text(", ");
    try writeDuration(writer, seconds);
    try writer.text(" in all");
}

/// A time as days, hours and minutes, rounded up to the minute: "2d 4h 10m", "45m".
pub fn writeDuration(writer: *Writer, seconds: u64) Error!void {
    assert(writer.context == .text);
    assert(seconds <= std.math.maxInt(u64) - 60);
    var text: [72]u8 = undefined;
    try writer.text(durationText(&text, seconds));
}

pub fn durationText(out: *[72]u8, seconds: u64) []const u8 {
    assert(seconds <= std.math.maxInt(u64) - 60);
    const minutes = (seconds + 59) / 60;
    const days = minutes / (24 * 60);
    const hours = (minutes / 60) % 24;
    const rest = minutes % 60;
    assert((days * 24 + hours) * 60 + rest == minutes);
    if (days > 0) return fits.print(out, "{d}d {d}h {d}m", .{ days, hours, rest });
    if (hours > 0) return fits.print(out, "{d}h {d}m", .{ hours, rest });
    return fits.print(out, "{d}m", .{rest});
}

/// The text box for the game: each level left, in order, as "<name> <level>".
fn writeImport(writer: *Writer, items: []const Item, sorted: []const u8, job: *const mine_type.Job) Error!void {
    assert(items.len == sorted.len);
    assert(writer.context == .text);
    try writer.raw(import_start);
    for (sorted) |at| {
        const held = heldOf(job, items[at].skill);
        if (held.level >= items[at].level) continue;
        var line: [training.name_size_max + 16]u8 = undefined;
        var line_writer: std.Io.Writer = .fixed(&line);
        // A name and " 5\n" fit the line (`name_size_max` and room for the rest).
        comptime assert(training.name_size_max + std.fmt.count(" {d}\n", .{std.math.maxInt(u32)}) <= training.name_size_max + 16);
        training.writeImportLine(&line_writer, &items[at]) catch unreachable;
        try writer.text(line_writer.buffered());
    }
    try writer.raw(import_end);
}

// ---- Goal forms ------------------------------------------------------------------------

/// A goal's skills as they are gathered: each skill once, at the highest level asked.
pub const Seeds = struct {
    list: [training.seeds_max]training.Seed = undefined,
    count: u8 = 0,
    /// More skills were asked than a goal takes: the rest are left out.
    cut: bool = false,

    pub fn add(seeds: *Seeds, skill: u32, level: u8) void {
        assert(skill > 0 and level >= 1 and level <= parts.level_max);
        assert(seeds.count <= training.seeds_max);
        for (seeds.list[0..seeds.count]) |*known| {
            if (known.skill != skill) continue;
            known.level = @max(known.level, level);
            return;
        }
        if (seeds.count == training.seeds_max) {
            seeds.cut = true;
            return;
        }
        seeds.list[seeds.count] = .{ .skill = skill, .level = level };
        seeds.count += 1;
    }
};

/// The goal forms themselves, empty, for the page to write outside its own form: a browser
/// drops a form inside a form, so each form's fields name theirs by ID instead.
pub const goal_forms = html.markup("<form id=\"plan-thing\" method=\"post\" action=\"/training/add\"></form>\n" ++
    "<form id=\"plan-chain\" method=\"post\" action=\"/training/add\"></form>\n");

/// Which of `goal_forms` a goal's fields belong to.
pub const GoalForm = enum {
    thing,
    chain,
};

/// The attribute that makes a field, whose tag is open, one of `form`'s.
fn writeFormName(writer: *Writer, form: GoalForm) Error!void {
    assert(writer.context == .tag);
    defer assert(writer.context == .tag);
    switch (form) {
        .thing => try writer.raw(comptime html.markup(" form=\"plan-thing\"")),
        .chain => try writer.raw(comptime html.markup(" form=\"plan-chain\"")),
    }
}

const goal_start = html.markup("<p><label>Add to the training plan of <select name=\"character\"");
const option_start = html.markup("<option");
const option_end = html.markup("</option>");
const select_end = html.markup("</select></label> <input type=\"hidden\" name=\"type\"");
const tag_end = html.markup(">");
const goal_button = html.markup(" <button type=\"submit\" name=\"goal\"");
const goal_button_end = html.markup("</button>");
const goal_end = html.markup("</p>\n");

/// A character to pick: its ID and name.
pub const Pick = struct { id: u32, name: []const u8 };

/// One button of a goal form: its words, its kind and its skills; a goal with no skill
/// gets no button.
pub const Button = struct { label: []const u8, kind: training.Kind, seeds: *const Seeds };

/// The fields that add a goal for thing `type_id` to a chosen character's plan: a list of
/// the person's characters and a button for each goal, all of `form`, one of `goal_forms`.
pub fn writeGoalFields(writer: *Writer, form: GoalForm, who: []const Pick, type_id: u32, buttons: []const Button) Error!void {
    assert(writer.context == .text);
    assert(buttons.len >= 1 and buttons.len <= 8);
    if (who.len == 0) return;
    var number: [16]u8 = undefined;
    try writer.raw(goal_start);
    try writeFormName(writer, form);
    try writer.raw(tag_end);
    for (who) |pick| {
        try writer.raw(option_start);
        try writer.attribute("value", fits.print(&number, "{d}", .{pick.id}));
        try writer.raw(tag_end);
        try writer.text(pick.name);
        try writer.raw(option_end);
    }
    try writer.raw(select_end);
    try writer.attribute("value", fits.print(&number, "{d}", .{type_id}));
    try writeFormName(writer, form);
    try writer.raw(tag_end);
    for (buttons) |button| {
        if (button.seeds.count == 0) continue;
        var value: [goal_value_size_max]u8 = undefined;
        try writer.raw(goal_button);
        try writer.attribute("value", goalValue(&value, button.kind, button.seeds));
        try writeFormName(writer, form);
        try writer.raw(tag_end);
        try writer.text(button.label);
        try writer.raw(goal_button_end);
    }
    try writer.raw(goal_end);
}

/// The longest goal value: a kind, "_" and every seed as "<skill>-<level>.".
pub const goal_value_size_max: u32 = 2 + training.seeds_max * ("2147483647-5.".len);

/// A goal button's value: "<kind>_<skill>-<level>.<skill>-<level>…", which
/// `login_characters.planForm` reads back.
pub fn goalValue(out: *[goal_value_size_max]u8, kind: training.Kind, seeds: *const Seeds) []const u8 {
    assert(seeds.count >= 1 and seeds.count <= training.seeds_max);
    var writer: std.Io.Writer = .fixed(out);
    defer assert(writer.end >= 4 and out[1] == '_');
    // Each seed fits its share of the buffer, and the kind its two bytes.
    comptime assert(2 + training.seeds_max * std.fmt.count(".{d}-{d}", .{ std.math.maxInt(i32), 5 }) <= goal_value_size_max + 1);
    writer.print("{d}_", .{@backingInt(kind)}) catch unreachable;
    for (seeds.list[0..seeds.count], 0..) |seed, at| {
        writer.print("{s}{d}-{d}", .{ if (at == 0) "" else ".", seed.skill, seed.level }) catch unreachable;
    }
    return writer.buffered();
}

const slot_start = html.markup("<form method=\"post\" action=\"/training/add\"><input type=\"hidden\" name=\"type\" value=\"0\"><input type=\"hidden\" name=\"character\"");
const slot_end = html.markup("</form>\n");
const plan_line_start = html.markup("<p>Training plan: ");
const plan_line_link = html.markup(". ");
const plan_line_end = html.markup("See it</a>.</p>\n");
const plan_line_none = html.markup("<p>No training plan yet.</p>\n");

/// A slot or planet skill to add: its ID, level and name.
pub const SlotSkill = struct { skill: u32, level: u8, name: []const u8 };

/// The industry overview's line for a character's plan: the levels left and a link to it,
/// then a button for each slot or planet skill that would add one next.
pub fn writePlanLine(writer: *Writer, character: u32, left: u16, nexts: []const SlotSkill) Error!void {
    assert(character > 0 and left <= training.levels_max);
    assert(writer.context == .text and nexts.len <= 4);
    var number: [32]u8 = undefined;
    if (left == 0) try writer.raw(plan_line_none) else {
        try writer.raw(plan_line_start);
        try writer.text(fits.print(&number, "{d}", .{left}));
        try writer.text(if (left == 1) " level to train" else " levels to train");
        try writer.raw(plan_line_link);
        try writer.numberedLink("/my-characters/", character);
        try writer.raw(plan_line_end);
    }
    if (nexts.len == 0) return;
    try writer.raw(slot_start);
    try writer.attribute("value", fits.print(&number, "{d}", .{character}));
    try writer.raw(tag_end);
    try writer.text("Add to the plan:");
    for (nexts) |next| {
        var seeds: Seeds = .{};
        seeds.add(next.skill, next.level);
        var value: [goal_value_size_max]u8 = undefined;
        try writer.raw(goal_button);
        try writer.attribute("value", goalValue(&value, .slots, &seeds));
        try writer.raw(tag_end);
        try writer.text(next.name);
        try writer.text(fits.print(&number, " {d}", .{next.level}));
        try writer.raw(goal_button_end);
    }
    try writer.raw(slot_end);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "training page: seeds merge at the highest level and stop at the bound" {
    var seeds: Seeds = .{};
    seeds.add(3380, 2);
    seeds.add(3387, 1);
    seeds.add(3380, 5);
    seeds.add(3380, 1);
    try testing.expectEqual(@as(u8, 2), seeds.count);
    try testing.expectEqual(training.Seed{ .skill = 3380, .level = 5 }, seeds.list[0]);
    var value: [goal_value_size_max]u8 = undefined;
    try testing.expectEqualStrings("1_3380-5.3387-1", goalValue(&value, .make, &seeds));
    // Read back as the form's parser does.
    var ask: training.Ask = .{};
    try training.parseSeeds(goalValue(&value, .make, &seeds)[2..], &ask);
    try testing.expectEqual(@as(u8, 2), ask.len);
    var full: Seeds = .{};
    for (0..training.seeds_max + 1) |n| full.add(@intCast(2_147_483_647 - n), 5);
    try testing.expect(full.cut and full.count == training.seeds_max);
    try testing.expect(goalValue(&value, .chain, &full).len <= goal_value_size_max);
}

test "training page: a goal form lists the characters and a button for each goal with skills" {
    var buffer: [4096]u8 = undefined;
    var writer: Writer = .init(&buffer);
    var make: Seeds = .{};
    make.add(3380, 1);
    const none: Seeds = .{};
    const who = [_]Pick{ .{ .id = 90000001, .name = "Ann" }, .{ .id = 90000002, .name = "B<b" } };
    try writeGoalFields(&writer, .thing, &who, 587, &.{ .{ .label = "Make", .kind = .make, .seeds = &make }, .{ .label = "Copy", .kind = .copy, .seeds = &none } });
    const page = writer.written();
    try testing.expect(std.mem.find(u8, page, "<option value=\"90000002\">B&lt;b</option>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"type\" value=\"587\" form=\"plan-thing\">") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"goal\" value=\"1_3380-1\" form=\"plan-thing\">Make</button>") != null);
    try testing.expect(std.mem.find(u8, page, "Copy") == null);
    try testing.expect(std.mem.find(u8, page, "<form") == null);
    var empty: Writer = .init(&buffer);
    try writeGoalFields(&empty, .thing, &.{}, 587, &.{.{ .label = "Make", .kind = .make, .seeds = &make }});
    try testing.expectEqual(@as(usize, 0), empty.written().len);
}

test "training page: the overview's plan line links the plan and offers the next slot skills" {
    var buffer: [2048]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writePlanLine(&writer, 90000001, 3, &.{.{ .skill = 24625, .level = 4, .name = "Advanced Mass Production" }});
    const page = writer.written();
    try testing.expect(std.mem.find(u8, page, "Training plan: 3 levels to train. <a href=\"/my-characters/90000001\">See it</a>.") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"character\" value=\"90000001\">") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"goal\" value=\"6_24625-4\">Advanced Mass Production 4</button>") != null);
    var none: Writer = .init(&buffer);
    try writePlanLine(&none, 90000001, 0, &.{});
    try testing.expectEqualStrings("<p>No training plan yet.</p>\n", none.written());
}

test "training page: a duration rounds up to the minute and drops empty larger units" {
    var text: [72]u8 = undefined;
    try testing.expectEqualStrings("0m", durationText(&text, 0));
    try testing.expectEqualStrings("1m", durationText(&text, 1));
    try testing.expectEqualStrings("1h 0m", durationText(&text, 3600));
    try testing.expectEqualStrings("2d 4h 10m", durationText(&text, 2 * 86400 + 4 * 3600 + 9 * 60 + 1));
}

fn testItem(skill: u32, level: u8, name: []const u8, requires: []const training.Seed) Item {
    var item: Item = .{ .skill = skill, .level = level, .goal_type = 587, .goal_kind = .make, .rank = 1, .primary = 165, .secondary = 166, .requires = undefined, .requires_len = @intCast(requires.len), .name = .{}, .goal_name = .{} };
    @memcpy(item.requires[0..requires.len], requires);
    @memcpy(item.name.bytes[0..name.len], name);
    item.name.len = @intCast(name.len);
    @memcpy(item.goal_name.bytes[0..6], "Rifter");
    item.goal_name.len = 6;
    return item;
}

test "training page: the plan leaves out what is trained, orders the rest, and gives times and the game's text" {
    const static = struct {
        var job: mine_type.Job = undefined;
        var buffer: [16 * 1024]u8 = undefined;
    };
    const job = &static.job;
    job.init(4, 90000001);
    job.count = 1;
    job.done = true;
    // Industry 1 is trained, 2 half way; Mass Production 1 is in the queue.
    job.plan[0] = testItem(3387, 1, "Mass Production", &.{.{ .skill = 3380, .level = 2 }});
    job.plan[1] = testItem(3380, 2, "Industry", &.{});
    job.plan[2] = testItem(3380, 1, "Industry", &.{});
    job.plan_len = 3;
    job.skills[0] = .{ .id = 3380, .name = .{}, .trained = 1, .active = 1, .points = 1000 };
    job.skills_len = 1;
    job.queue[0] = .{ .id = 3387, .name = .{}, .level = 1, .position = 0, .starts = null, .finishes = null };
    job.queue_len = 1;
    job.attributes = .{ .charisma = 17, .intelligence = 27, .memory = 21, .perception = 20, .willpower = 19 };
    var writer: Writer = .init(&static.buffer);
    try writePlan(&writer, job, .{ .skills = true });
    const page = writer.written();
    // Industry 2 lacks 415 points at 37.5 a minute: 664 s, 12 minutes; Mass Production 1,
    // 250 points: 400 s, 7 minutes.
    const industry = std.mem.find(u8, page, "<tr><td>Industry</td><td>2</td><td>12m</td><td>make Rifter</td>").?;
    const mass = std.mem.find(u8, page, "<tr><td>Mass Production <small>(in the queue)</small></td><td>1</td><td>7m</td>").?;
    try testing.expect(industry < mass);
    try testing.expect(std.mem.find(u8, page, "<td>Industry</td><td>1</td>") == null);
    try testing.expect(std.mem.find(u8, page, "<p>2 levels to train, 18m in all.</p>") != null);
    try testing.expect(std.mem.find(u8, page, "readonly rows=\"10\" cols=\"40\">Industry 2\nMass Production 1\n</textarea>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"skill\" value=\"3380\"><input type=\"hidden\" name=\"level\" value=\"2\">") != null);
    // Without attributes the times aren't known and the page says why.
    job.attributes = null;
    writer = .init(&static.buffer);
    try writePlan(&writer, job, .{ .skills = false });
    try testing.expect(std.mem.find(u8, writer.written(), "Attributes aren't read yet") != null);
    try testing.expect(std.mem.find(u8, writer.written(), "Skills aren't read yet") != null);
    try testing.expect(std.mem.find(u8, writer.written(), "<p>2 levels to train.</p>") != null);
    // Everything trained.
    job.skills[0].trained = 2;
    job.skills[1] = .{ .id = 3387, .name = .{}, .trained = 1, .active = 1, .points = 250 };
    job.skills_len = 2;
    writer = .init(&static.buffer);
    try writePlan(&writer, job, .{ .skills = true });
    try testing.expectEqualStrings("<h2>Training plan</h2>\n<p>Everything in the plan is trained.</p>\n", writer.written());
    job.plan_len = 0;
    writer = .init(&static.buffer);
    try writePlan(&writer, job, .{ .skills = true });
    try testing.expect(std.mem.find(u8, writer.written(), "No plan yet.") != null);
}
