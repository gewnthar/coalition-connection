//! Who can do it (roadmap core 87): the parts of the Build page that set the person's
//! characters against what a thing takes.
//!
//!   The table: one row for each character, one column for each activity the thing's
//!   blueprint has (make or react, copy, material research, time research, invent). A cell
//!   says yes, or names each missing skill with the level held and the level needed, the
//!   first three of them. Whoever misses the fewest skill levels comes first; a tie keeps
//!   the characters' order by name. Beside each name stand its free slots of each kind a
//!   column needs, from its jobs holding a slot and its slot skills (src/industry/slots.zig).
//!
//!   Invention, for a thing whose blueprint is invented: the chance with each character's
//!   own skills, after EVE University's wiki, "Invention" (wiki.eveuniversity.org/Invention,
//!   read 2026-12-31), as CCP's "Lighting the invention bulb" (2014) set it:
//!       chance = base × (1 + (science 1 + science 2) / 30 + encryption / 40)
//!   where the encryption skill is the one named "... Encryption Methods". Decryptors are
//!   left out. Then the average number of tries for the copies the runs need, and the
//!   datacores for them at EVE's average prices.
//!
//!   Worth: what the made things are worth at EVE's average price, less the materials, the
//!   fee and the datacores, for the run and per hour of the job's time before skills. No
//!   number when a price is missing.
//!
//! Inputs:
//!   The recipe's snapshot, the person's job (src/industry/mine.zig), the plan.
//!
//! Outputs:
//!   HTML, through the shared writer; a page past its buffer fails as a whole.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const book_type = @import("../industry/book.zig");
const by_hand = @import("../industry/by_hand.zig");
const slots = @import("../industry/slots.zig");
const mine = @import("../industry/mine.zig");
const plan_type = @import("build_plan.zig");
const page = @import("build_page.zig");

const Book = book_type.Book;
const Skill = book_type.Skill;
const Writer = html.Writer;
const Error = html.render.Error;
const Snapshot = plan_type.Snapshot;
const Plan = plan_type.Plan;

/// The most columns: make or react, and the blueprint's four other activities.
pub const columns_max: u32 = 5;
/// The most missing skills a cell names; past them it says how many more.
pub const missing_shown_max: u32 = 3;
const who_max = mine.who_max;

comptime {
    assert(columns_max == mine.activities_max);
    assert(who_max <= std.math.maxInt(u16));
}

const p_start = html.markup("<p>");
const p_end = html.markup("</p>\n");
const h3_start = html.markup("<h3>");
const h3_end = html.markup("</h3>\n");
const table_start = html.markup("<table>\n<thead><tr><th>Character</th>");
const th_start = html.markup("<th>");
const th_end = html.markup("</th>");
const head_end = html.markup("</tr></thead>\n<tbody>\n");
const row_start = html.markup("<tr><td>");
const cell = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</tbody>\n</table>\n");
const tick_mine = html.markup("<p>Tick My characters on <a href=\"/characters\">Manage characters and features</a> to see which of your characters can do it.</p>\n");

/// One column of the table: an activity and the skills it takes.
pub const Column = struct {
    label: []const u8,
    skills: []const Skill,
    class: slots.Class,
};

/// The table's columns: the recipe's own activity, then each other activity the job read.
pub fn columnsOf(snapshot: *const Snapshot, job: *const mine.Job, out: *[columns_max]Column) u8 {
    assert(snapshot.recipe.activity != .planet);
    assert(job.activity_count <= mine.activities_max);
    const making = snapshot.recipe.activity == .manufacturing;
    out[0] = .{
        .label = if (making) "Make" else "React",
        .skills = snapshot.skillSlice(),
        .class = if (making) .manufacturing else .reactions,
    };
    var count: u8 = 1;
    for (job.activities[0..job.activity_count]) |*activity| {
        const label: []const u8 = switch (activity.kind) {
            .copying => "Copy",
            .material => "Material research",
            .time => "Time research",
            .invention => "Invent",
            .invented_from => continue,
        };
        out[count] = .{ .label = label, .skills = activity.skillSlice(), .class = .science };
        count += 1;
    }
    assert(count >= 1 and count <= columns_max);
    return count;
}

/// Each character's index in `job.who`, whoever misses the fewest skill levels first.
pub fn orderOf(columns: []const Column, job: *const mine.Job, out: *[who_max]u16) []const u16 {
    assert(columns.len <= columns_max);
    assert(job.who_count <= who_max);
    var missing: [who_max]u32 = undefined;
    for (0..job.who_count) |at| {
        const who: u32 = @intCast(at);
        var sum: u32 = 0;
        for (columns) |column| sum += levelsMissing(column.skills, job, who);
        missing[at] = sum;
        out[at] = @intCast(at);
    }
    const order = out[0..job.who_count];
    // Insertion sort keeps a tie in name order; 256 rows at most.
    std.sort.insertion(u16, order, &missing, lessMissing);
    assert(order.len == 0 or missing[order[0]] <= missing[order[order.len - 1]]);
    return order;
}

fn lessMissing(missing: *const [who_max]u32, a: u16, b: u16) bool {
    return missing[a] < missing[b];
}

/// The skill levels character `who` lacks of `skills`; a skill not read lacks every level.
pub fn levelsMissing(skills: []const Skill, job: *const mine.Job, who: u32) u32 {
    assert(who < job.who_count);
    assert(skills.len <= mine.skills_max);
    var sum: u32 = 0;
    for (skills) |skill| sum += skill.level -| (job.levelOf(who, skill.type_id) orelse 0);
    assert(sum <= skills.len * slots.level_max);
    return sum;
}

/// The table, or why it can't be shown.
pub fn writeTable(writer: *Writer, snapshot: *const Snapshot, job: *const mine.Job) Error!void {
    assert(job.who_count <= who_max);
    assert(writer.context == .text);
    try writer.raw(h3_start);
    try writer.text("Who can do it");
    try writer.raw(h3_end);
    if (job.who_count == 0) return page.sentence(writer, "You have no characters yet.");
    if (snapshot.recipe.activity == .planet) return page.sentence(writer, "Making it on a planet takes no skill.");
    if (!job.mine_ticked) return writer.raw(tick_mine);
    var columns: [columns_max]Column = undefined;
    const count = columnsOf(snapshot, job, &columns);
    var order: [who_max]u16 = undefined;
    try writer.raw(table_start);
    for (columns[0..count]) |column| {
        try writer.raw(th_start);
        try writer.text(column.label);
        try writer.raw(th_end);
    }
    try writer.raw(head_end);
    for (orderOf(columns[0..count], job, &order)) |who| {
        try writer.raw(row_start);
        try writer.text(job.who[who].nameSlice());
        try writeFree(writer, columns[0..count], job, who);
        for (columns[0..count]) |column| {
            try writer.raw(cell);
            try writeCell(writer, column.skills, job, who);
        }
        try writer.raw(row_end);
    }
    try writer.raw(table_end);
    if (job.skills_cut) try page.sentence(writer, "Some skills couldn't be checked: there were too many. A cell that names one as missing may be wrong.");
}

/// " (2 manufacturing, 5 science free)" for the kinds the columns need.
fn writeFree(writer: *Writer, columns: []const Column, job: *const mine.Job, who: u16) Error!void {
    assert(columns.len >= 1 and columns.len <= columns_max);
    assert(who < job.who_count);
    if (!job.ask.slots) return;
    const use = &job.slot_use[who];
    if (!use.read) return writer.text(" (jobs not read yet)");
    var levels: slots.Levels = undefined;
    for (by_hand.slot_skills, 0..) |skill, at| levels[at] = job.levelOf(who, skill.id) orelse 0;
    var buffer: [48]u8 = undefined;
    var written: u8 = 0;
    for (slots.classes[0..3]) |class| {
        const wanted = for (columns) |column| {
            if (column.class == class) break true;
        } else false;
        if (!wanted) continue;
        const meter: slots.Meter = @fromBackingInt(@backingInt(class));
        const free = slots.available(meter, &levels) -| use.held[@backingInt(class)];
        const label: []const u8 = switch (class) {
            .manufacturing => "manufacturing",
            .science => "science",
            .reactions => "reaction",
            .unknown => unreachable,
        };
        try writer.text(if (written == 0) " (" else ", ");
        try writer.text(fits.print(&buffer, "{d} ", .{free}));
        try writer.text(label);
        written += 1;
    }
    assert(written >= 1);
    try writer.text(" free)");
}

/// "yes", or each missing skill with the level held and needed, the first three.
fn writeCell(writer: *Writer, skills: []const Skill, job: *const mine.Job, who: u32) Error!void {
    assert(who < job.who_count);
    assert(skills.len <= mine.skills_max);
    var shown: u32 = 0;
    var more: u32 = 0;
    for (skills) |skill| {
        const held = job.levelOf(who, skill.type_id);
        if (held != null and held.? >= skill.level) continue;
        if (shown == missing_shown_max) {
            more += 1;
            continue;
        }
        if (shown > 0) try writer.text(", ");
        try writeSkillName(writer, job, skill.type_id);
        var buffer: [32]u8 = undefined;
        if (held) |level| {
            try writer.text(fits.print(&buffer, " {d} of {d}", .{ level, skill.level }));
        } else try writer.text(fits.print(&buffer, " {d}, not checked", .{skill.level}));
        shown += 1;
    }
    if (shown == 0) return writer.text("yes");
    var buffer: [32]u8 = undefined;
    if (more > 0) try writer.text(fits.print(&buffer, ", and {d} more", .{more}));
    assert(shown <= missing_shown_max);
}

pub fn writeSkillName(writer: *Writer, job: *const mine.Job, skill: u32) Error!void {
    assert(skill > 0);
    assert(writer.context == .text);
    const name = job.nameOf(skill);
    if (name.len > 0) return writer.text(name);
    var buffer: [24]u8 = undefined;
    try writer.text(fits.print(&buffer, "Skill {d}", .{skill}));
}

// ---- Invention ---------------------------------------------------------------------------

/// A character's invention chance in parts per million, from the base chance and its levels
/// of the two science skills and the encryption skill.
pub fn chancePpm(base_ppm: u32, science: u8, encryption: u8) u32 {
    assert(base_ppm <= 1_000_000);
    assert(science <= 2 * slots.level_max and encryption <= slots.level_max);
    // 1 + s/30 + e/40 = (120 + 4s + 3e) / 120.
    const scaled = @as(u64, base_ppm) * (120 + 4 * @as(u64, science) + 3 * @as(u64, encryption)) / 120;
    const result: u32 = @intCast(@min(scaled, 1_000_000));
    assert(result >= base_ppm or base_ppm == 0);
    return result;
}

/// Whether `skill` is an encryption skill, by its name.
fn isEncryption(job: *const mine.Job, skill: u32) bool {
    assert(skill > 0);
    assert(job.skill_count <= mine.skill_union_max);
    return std.mem.endsWith(u8, job.nameOf(skill), "Encryption Methods");
}

/// Character `who`'s chance at the invention, or null when it lacks a skill it takes.
pub fn chanceOf(activity: *const mine.Activity, job: *const mine.Job, who: u32) ?u32 {
    assert(activity.kind == .invented_from);
    assert(who < job.who_count);
    var science: u8 = 0;
    var sciences: u8 = 0;
    var encryption: u8 = 0;
    for (activity.skillSlice()) |skill| {
        const level = job.levelOf(who, skill.type_id) orelse return null;
        if (level < skill.level) return null;
        if (isEncryption(job, skill.type_id)) {
            encryption = @max(encryption, level);
        } else if (sciences < 2) {
            science += level;
            sciences += 1;
        }
    }
    return chancePpm(activity.chance_ppm, science, encryption);
}

/// The best chance among the person's characters, and whose; null when none can invent it.
pub const Best = struct { who: u32, ppm: u32 };

pub fn bestChance(activity: *const mine.Activity, job: *const mine.Job) ?Best {
    assert(activity.kind == .invented_from);
    assert(job.who_count <= who_max);
    var best: ?Best = null;
    for (0..job.who_count) |at| {
        const ppm = chanceOf(activity, job, @intCast(at)) orelse continue;
        if (best == null or ppm > best.?.ppm) best = .{ .who = @intCast(at), .ppm = ppm };
    }
    assert(best == null or best.?.ppm >= activity.chance_ppm);
    return best;
}

/// What invention adds: tries in hundredths, and the datacores' cost in cents, or null
/// when a datacore has no price.
pub const Invented = struct { copies: u64, tries_hundredths: u64, cost: ?u64 };

/// The copies `runs` need, the average tries for them at `ppm`, and their datacores' cost.
pub fn inventedFor(book: *const Book, activity: *const mine.Activity, runs: u32, ppm: u32) Invented {
    assert(activity.kind == .invented_from and activity.runs >= 1);
    assert(ppm >= 1 and ppm <= 1_000_000);
    const copies = std.math.divCeil(u64, runs, activity.runs) catch unreachable;
    // At most 1,000,000 runs a copy each, at a chance of at least one in a million.
    const tries_hundredths = std.math.divCeil(u64, copies * 100_000_000, ppm) catch unreachable;
    var per_try: u128 = 0;
    var priced = true;
    for (activity.materialSlice()) |material| {
        const item = book.itemOf(material.type_id);
        const cents = if (item) |known| known.average_cents else null;
        if (cents) |each| per_try += @as(u128, each) * material.quantity else priced = false;
    }
    const total = std.math.divCeil(u128, per_try * copies * 1_000_000, ppm) catch unreachable;
    const cost: ?u64 = if (priced and total <= std.math.maxInt(u64)) @intCast(total) else null;
    assert(tries_hundredths >= copies * 100);
    return .{ .copies = copies, .tries_hundredths = tries_hundredths, .cost = cost };
}

/// The invention's part of the page; returns the datacores' cost it adds, if known.
pub fn writeInvention(writer: *Writer, book: *const Book, job: *const mine.Job, runs: u32) Error!?u64 {
    assert(runs >= 1);
    assert(writer.context == .text);
    const activity = job.activityOf(.invented_from) orelse return 0;
    try writer.raw(h3_start);
    try writer.text("Invention");
    try writer.raw(h3_end);
    try writer.raw(p_start);
    try writer.text("Its blueprint is invented from ");
    try page.writeName(writer, book, activity.source);
    var buffer: [96]u8 = undefined;
    var percent: [16]u8 = undefined;
    try writer.text(", at a base chance of ");
    try writer.text(ppmText(&percent, activity.chance_ppm));
    try writer.text(fits.print(&buffer, "%, each success a copy of {d} runs. ", .{activity.runs}));
    const best = if (job.mine_ticked) bestChance(activity, job) else null;
    const ppm = if (best) |found| found.ppm else activity.chance_ppm;
    if (best) |found| {
        try writer.text(job.who[found.who].nameSlice());
        try writer.text(" has the best chance, ");
        try writer.text(ppmText(&percent, found.ppm));
        try writer.text("%.");
    } else try writer.text(if (job.mine_ticked) "None of your characters has every skill it takes, so the base chance is used." else "Tick My characters to use your characters' skills.");
    try writer.raw(p_end);
    const invented = inventedFor(book, activity, runs, ppm);
    try writer.raw(p_start);
    try writer.text(fits.print(&buffer, "{d} runs need {d} copies: about ", .{ runs, invented.copies }));
    try writeHundredthsPlain(writer, invented.tries_hundredths);
    try writer.text(" tries on average, each taking ");
    for (activity.materialSlice(), 0..) |material, at| {
        if (at > 0) try writer.text(", ");
        try page.writeCount(writer, material.quantity);
        try writer.text(" ");
        try page.writeName(writer, book, material.type_id);
    }
    if (invented.cost) |cents| {
        try writer.text(". The datacores cost about ");
        try page.writeIsk(writer, cents);
        try writer.text(" at EVE's average prices, added to the worth below. Decryptors are left out.");
    } else try writer.text(". A datacore has no price, so their cost isn't known. Decryptors are left out.");
    try writer.raw(p_end);
    return invented.cost;
}

/// Parts per million as a percentage with two decimals.
pub fn ppmText(buffer: *[16]u8, ppm: u32) []const u8 {
    assert(ppm <= 1_000_000);
    const hundredths = (ppm + 50) / 100;
    const text = fits.print(buffer, "{d}.{d:0>2}", .{ hundredths / 100, @as(u7, @intCast(hundredths % 100)) });
    assert(text.len >= 4);
    return text;
}

fn writeHundredthsPlain(writer: *Writer, value: u64) Error!void {
    assert(writer.context == .text);
    try page.writeCount(writer, value / 100);
    var buffer: [4]u8 = undefined;
    const decimals = fits.print(&buffer, ".{d:0>2}", .{@as(u7, @intCast(value % 100))});
    assert(decimals.len == 3);
    try writer.text(decimals);
}

// ---- Worth -------------------------------------------------------------------------------

/// The worth of a run less its costs, in cents, for the run and per hour; null with a
/// missing price.
pub const Worth = struct { run: i128, hourly: i128 };

pub fn worthOf(book: *const Book, snapshot: *const Snapshot, plan: *const Plan, invention: ?u64) ?Worth {
    assert(plan.runs >= 1 or plan.made == 0);
    assert(snapshot.recipe.per_run >= 1);
    if (plan.unpriced or plan.fee_unpriced or plan.runs == 0) return null;
    const extra = invention orelse return null;
    const item = book.itemOf(snapshot.recipe.product) orelse return null;
    const price = item.average_cents orelse return null;
    const value = @as(i128, price) * plan.made;
    const run = value - plan.cost_all - plan.fee - extra;
    const seconds = @as(i128, snapshot.recipe.time) * plan.runs;
    // A recipe of no time has no hourly worth to speak of; it reads as the whole run.
    const hourly = if (seconds == 0) run else @divTrunc(run * 3600, seconds);
    assert(seconds >= 0);
    return .{ .run = run, .hourly = hourly };
}

pub fn writeWorth(writer: *Writer, book: *const Book, snapshot: *const Snapshot, plan: *const Plan, invention: ?u64) Error!void {
    assert(writer.context == .text);
    assert(plan.cost_missing <= plan.cost_all);
    try writer.raw(p_start);
    const worth = worthOf(book, snapshot, plan, invention) orelse {
        try writer.text("What it is worth isn't worked out: a price is missing.");
        return writer.raw(p_end);
    };
    try writer.text("Worth, at EVE's average prices (not Jita's), less the materials, the fee and any datacores: ");
    try writeSignedIsk(writer, worth.run);
    try writer.text(" for the run, ");
    try writeSignedIsk(writer, worth.hourly);
    try writer.text(" an hour of the job's time before skills.");
    try writer.raw(p_end);
}

fn writeSignedIsk(writer: *Writer, cents: i128) Error!void {
    assert(writer.context == .text);
    const size = @abs(cents);
    if (size > std.math.maxInt(u64)) return writer.text("more than fits in 64 bits");
    if (cents < 0) try writer.text("-");
    try page.writeIsk(writer, @intCast(size));
}

// ---- The whole chain ---------------------------------------------------------------------

const h4_start = html.markup("<h4>");
const h4_end = html.markup("</h4>\n");
const list_start = html.markup("<ul>\n");
const item_start = html.markup("<li>");
const item_end = html.markup("</li>\n");
const list_end = html.markup("</ul>\n");

/// How many of the person's characters have every skill `skills` names at its level.
pub fn ableCount(skills: []const Skill, job: *const mine.Job) u32 {
    assert(skills.len <= mine.skills_max);
    assert(job.who_count <= who_max);
    var count: u32 = 0;
    for (0..job.who_count) |at| {
        if (plan_type.missingCount(skills, job, @intCast(at)) == 0) count += 1;
    }
    assert(count <= job.who_count);
    return count;
}

/// The skills no character has at the level some part needs, each once at the highest
/// level needed, in the order the parts first name them.
pub const Nobody = struct {
    skills: [mine.skill_union_max]Skill = undefined,
    count: u16 = 0,
    cut: bool = false,

    pub fn add(nobody: *Nobody, skill: Skill) void {
        assert(skill.type_id > 0 and skill.level >= 1);
        assert(nobody.count <= mine.skill_union_max);
        for (nobody.skills[0..nobody.count]) |*known| {
            if (known.type_id != skill.type_id) continue;
            known.level = @max(known.level, skill.level);
            return;
        }
        if (nobody.count == mine.skill_union_max) {
            nobody.cut = true;
            return;
        }
        nobody.skills[nobody.count] = skill;
        nobody.count += 1;
    }
};

/// Whether some character has `skill` at its level.
fn anyoneHas(skill: Skill, job: *const mine.Job) bool {
    assert(skill.type_id > 0);
    assert(job.who_count <= who_max);
    for (0..job.who_count) |at| {
        const level = job.levelOf(@intCast(at), skill.type_id) orelse continue;
        if (level >= skill.level) return true;
    }
    return false;
}

/// For each part made, how many characters can make it, and the skills nobody has yet.
pub fn writeChainWho(writer: *Writer, book: *const Book, job: *const mine.Job, made: []const u32) Error!void {
    assert(made.len <= mine.chain_max);
    assert(writer.context == .text);
    try writer.raw(h4_start);
    try writer.text("Who can make each part");
    try writer.raw(h4_end);
    if (job.who_count == 0) return page.sentence(writer, "You have no characters yet.");
    if (!job.mine_ticked) return writer.raw(tick_mine);
    var nobody: Nobody = .{};
    var buffer: [48]u8 = undefined;
    try writer.raw(list_start);
    for (made) |type_id| {
        const recipe = book.recipeOf(type_id) orelse continue;
        const skills = book.skillsOf(recipe);
        try writer.raw(item_start);
        try page.writeName(writer, book, type_id);
        try writer.text(fits.print(&buffer, ": {d} of {d}", .{ ableCount(skills, job), job.who_count }));
        try writer.raw(item_end);
        for (skills) |skill| {
            if (!anyoneHas(skill, job)) nobody.add(skill);
        }
    }
    try writer.raw(list_end);
    try writer.raw(p_start);
    if (nobody.count == 0) {
        try writer.text("Each part can be made by one of your characters.");
    } else {
        try writer.text("Skills none of your characters has yet: ");
        for (nobody.skills[0..nobody.count], 0..) |skill, at| {
            if (at > 0) try writer.text(", ");
            try writeSkillName(writer, job, skill.type_id);
            try writer.text(fits.print(&buffer, " {d}", .{skill.level}));
        }
        try writer.text(".");
    }
    try writer.raw(p_end);
    if (job.skills_cut or nobody.cut) try page.sentence(writer, "Some skills couldn't be checked: there were too many.");
}
