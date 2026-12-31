//! Who can do it (roadmap core 87): the parts of the Build page that set the person's
//! characters against what a thing takes.
//!
//!   The table: one row for each character, one column for each activity the thing's
//!   blueprint has (make or react, copy, material research, time research, invent). A cell
//!   says yes, or names each missing skill with the level held and the level needed.
//!   Whoever misses the fewest skill levels comes first; a tie keeps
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
const training_page = @import("training_page.zig");
const Writer = html.Writer;
const Error = html.render.Error;
const Snapshot = plan_type.Snapshot;
const Plan = plan_type.Plan;

/// The most columns: make or react, and the blueprint's four other activities.
pub const columns_max: u32 = 5;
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
    assert(a < who_max and b < who_max);
    assert(a != b);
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
    try writeGoals(writer, snapshot.recipe.product, columns[0..count], job);
}

/// The fields that add what a character should be able to do with the thing to its
/// training plan: make or react, copy, research (material and time together) and invent,
/// each with the skills its column takes.
fn writeGoals(writer: *Writer, product: u32, columns: []const Column, job: *const mine.Job) Error!void {
    assert(columns.len >= 1 and columns.len <= columns_max);
    assert(job.who_count <= who_max);
    var seeds: [4]training_page.Seeds = @splat(.{});
    for (columns, 0..) |column, at| {
        const slot: usize = if (at == 0) 0 else if (std.mem.eql(u8, column.label, "Copy")) 1 else if (std.mem.eql(u8, column.label, "Invent")) 3 else 2;
        for (column.skills) |skill| {
            if (skill.level >= 1) seeds[slot].add(skill.type_id, skill.level);
        }
    }
    var who: [who_max]training_page.Pick = undefined;
    for (job.who[0..job.who_count], who[0..job.who_count]) |*character, *pick| pick.* = .{ .id = character.id, .name = character.nameSlice() };
    const buttons = [_]training_page.Button{
        .{ .label = columns[0].label, .kind = .make, .seeds = &seeds[0] },
        .{ .label = "Copy", .kind = .copy, .seeds = &seeds[1] },
        .{ .label = "Research", .kind = .research, .seeds = &seeds[2] },
        .{ .label = "Invent", .kind = .invent, .seeds = &seeds[3] },
    };
    try training_page.writeGoalFields(writer, .thing, who[0..job.who_count], product, &buttons);
}

/// " (2 manufacturing, 5 science free)" for the kinds the columns need.
fn writeFree(writer: *Writer, columns: []const Column, job: *const mine.Job, who: u16) Error!void {
    assert(columns.len >= 1 and columns.len <= columns_max);
    assert(who < job.who_count);
    if (!job.ask.slots) return;
    const use = &job.slot_use[who];
    if (!use.ticked) return writer.text(" (tick Industry jobs to see free slots)");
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

/// "yes", or each missing skill with the level held and needed.
fn writeCell(writer: *Writer, skills: []const Skill, job: *const mine.Job, who: u32) Error!void {
    assert(who < job.who_count);
    assert(skills.len <= mine.skills_max);
    var shown: u32 = 0;
    for (skills) |skill| {
        const held = job.levelOf(who, skill.type_id);
        if (held != null and held.? >= skill.level) continue;
        if (shown > 0) try writer.text(", ");
        try writeSkillName(writer, job, skill.type_id);
        var buffer: [32]u8 = undefined;
        if (held) |level| {
            try writer.text(fits.print(&buffer, " {d} of {d}", .{ level, skill.level }));
        } else try writer.text(fits.print(&buffer, " {d}, not checked", .{skill.level}));
        shown += 1;
    }
    if (shown == 0) try writer.text("yes");
    assert(shown <= skills.len);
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
    assert(result <= 1_000_000);
    // Every skill at its highest raises the chance by at most 175/120.
    assert(@as(u64, result) * 120 <= @as(u64, base_ppm) * 175);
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
    assert(best == null or best.?.who < job.who_count);
    return best;
}

/// What invention adds: tries in hundredths, and the datacores' cost in cents, or null
/// when a datacore has no price.
pub const Invented = struct { copies: u64, tries_hundredths: u64, cost: ?u64 };

/// The copies `runs` need, the average tries for them at `ppm`, and their datacores' cost.
pub fn inventedFor(book: *const Book, activity: *const mine.Activity, runs: u32, ppm: u32) Invented {
    assert(activity.kind == .invented_from and activity.runs >= 1);
    assert(ppm >= 1 and ppm <= 1_000_000);
    const copies = ceilDiv(runs, activity.runs);
    // At most 2^32 copies, at a chance of at least one in a million: within 64 bits.
    const tries: u128 = ceilDiv(@as(u128, copies) * 100_000_000, ppm);
    const tries_hundredths: u64 = @intCast(tries);
    var per_try: u128 = 0;
    var priced = true;
    for (activity.materialSlice()) |material| {
        const item = book.itemOf(material.type_id);
        const cents = if (item) |known| known.average_cents else null;
        if (cents) |each| per_try += @as(u128, each) * material.quantity else priced = false;
    }
    const total = ceilDiv(per_try * copies * 1_000_000, ppm);
    const cost: ?u64 = if (priced and total <= std.math.maxInt(u64)) @intCast(total) else null;
    assert(tries_hundredths >= copies * 100);
    return .{ .copies = copies, .tries_hundredths = tries_hundredths, .cost = cost };
}

/// `a / b` rounded up; `b` is never 0.
fn ceilDiv(a: anytype, b: anytype) @TypeOf(a) {
    assert(b > 0);
    const result = a / b + @intFromBool(a % b != 0);
    assert(result <= a);
    assert(result >= a / b);
    return result;
}

/// The invention's part of the page; returns the datacores' cost it adds, if known.
pub fn writeInvention(writer: *Writer, book: *const Book, job: *const mine.Job, runs: u32, cost_all: u64) Error!?u64 {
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
        try writer.text(" at EVE's average prices; with them, all of it costs ");
        try page.writeIsk(writer, cost_all +| cents);
        try writer.text(". The worth below takes them off. Decryptors are left out.");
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
    assert(seconds == 0 or @abs(hourly) <= @abs(run) * 3600);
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
    assert(size <= @as(u128, std.math.maxInt(i128)) + 1);
    if (cents < 0) try writer.text("-");
    if (size > std.math.maxInt(u64)) return writer.text("more than fits in 64 bits");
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
pub fn writeChainWho(writer: *Writer, book: *const Book, job: *const mine.Job, made: []const u32, product: u32) Error!void {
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
        // Planet work's skills are no recipe's: it isn't counted, rather than counted as free.
        if (recipe.activity == .planet) continue;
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
    try writeChainGoal(writer, book, job, made, product);
}

/// The fields that add every skill the chain's parts take to a character's training plan.
fn writeChainGoal(writer: *Writer, book: *const Book, job: *const mine.Job, made: []const u32, product: u32) Error!void {
    assert(made.len <= mine.chain_max);
    assert(product > 0);
    assert(job.who_count <= who_max);
    if (made.len == 0) return;
    var seeds: training_page.Seeds = .{};
    for (made) |type_id| {
        const recipe = book.recipeOf(type_id) orelse continue;
        if (recipe.activity == .planet) continue;
        for (book.skillsOf(recipe)) |skill| {
            if (skill.level >= 1) seeds.add(skill.type_id, skill.level);
        }
    }
    var who: [who_max]training_page.Pick = undefined;
    for (job.who[0..job.who_count], who[0..job.who_count]) |*character, *pick| pick.* = .{ .id = character.id, .name = character.nameSlice() };
    const button: training_page.Button = .{ .label = "The whole chain", .kind = .chain, .seeds = &seeds };
    try training_page.writeGoalFields(writer, .chain, who[0..job.who_count], product, &.{button});
    if (seeds.cut) try page.sentence(writer, "The chain takes more skills than one plan's goal holds: the rest can be added from each part's page.");
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    book: Book = .{},
    snapshot: Snapshot = undefined,
    ask: mine.Ask = .{},
    job: mine.Job = undefined,
    buffer: [256 * 1024]u8 = undefined,

    /// The Rifter, its blueprint's copying and invention, and the Jaguar's invention from
    /// it; Ann, Bob and Cat, with the skills each test gives them.
    fn setUp(fixture: *Fixture, who: u32) !void {
        assert(who >= 1 and who <= who_max);
        fixture.book.clear();
        _ = try fixture.book.addRecipe(&book_type.rifter_row);
        const items = [_]book_type.Item{
            book_type.testItem(587, 25, "Rifter", null, 50_000_000, 40_000_000),
            book_type.testItem(20172, 333, "Datacore - Mechanical Engineering", null, 10_000, null),
            book_type.testItem(20424, 333, "Datacore - Minmatar Starship Engineering", null, 5_000, null),
        };
        for (&items) |*item| try fixture.book.addItem(item);
        fixture.snapshot.take(&fixture.book, fixture.book.recipeOf(587).?);
        fixture.ask = .{ .blueprint = 691, .activities = true, .names = true, .slots = true };
        for (fixture.snapshot.skillSlice()) |skill| fixture.ask.addSkill(skill.type_id);
        for (by_hand.slot_skills) |skill| fixture.ask.addSkill(skill.id);
        for ([_]u32{ 3402, 11445, 11452, 21791, 3403, 3404 }) |skill| fixture.ask.addSkill(skill);
        fixture.job.init(1, &fixture.ask);
        fixture.job.done = true;
        fixture.job.mine_ticked = true;
        fixture.job.who_count = who;
        const names = [_][]const u8{ "Ann", "Bob", "Cat" };
        for (0..who) |at| {
            const character = &fixture.job.who[at];
            const name = if (at < names.len) names[at] else "Alt";
            character.* = .{ .id = @intCast(90000001 + at), .name = undefined, .name_len = @intCast(name.len), .shown = true };
            @memcpy(character.name[0..name.len], name);
            fixture.job.levels[at] = @splat(0);
            fixture.job.slot_use[at] = .{ .held = @splat(0), .ticked = true, .read = true };
        }
        for (fixture.job.names[0..fixture.job.skill_count], fixture.job.skillSlice()) |*name, skill| {
            const text: []const u8 = switch (skill) {
                3380 => "Industry",
                21791 => "Minmatar Encryption Methods",
                11445 => "Minmatar Starship Engineering",
                11452 => "Mechanical Engineering",
                else => "",
            };
            name.len = @intCast(text.len);
            @memcpy(name.bytes[0..text.len], text);
        }
        fixture.addActivity(.copying, 691, 0, 0, &.{}, &.{.{ .type_id = 3380, .level = 1 }});
        fixture.addActivity(.invention, 691, 0, 0, &.{}, &.{ .{ .type_id = 3402, .level = 1 }, .{ .type_id = 3403, .level = 2 }, .{ .type_id = 3404, .level = 3 }, .{ .type_id = 11445, .level = 1 } });
        const datacores = [_]book_type.Input{ .{ .type_id = 20172, .quantity = 2 }, .{ .type_id = 20424, .quantity = 2 } };
        fixture.addActivity(.invented_from, 681, 300_000, 10, &datacores, &.{ .{ .type_id = 11445, .level = 1 }, .{ .type_id = 11452, .level = 1 }, .{ .type_id = 21791, .level = 1 } });
    }

    fn addActivity(fixture: *Fixture, kind: mine.Kind, source: u32, ppm: u32, runs: u32, materials: []const book_type.Input, skills: []const Skill) void {
        const activity = &fixture.job.activities[fixture.job.activity_count];
        activity.* = .{ .kind = kind, .source = source, .chance_ppm = ppm, .runs = runs, .materials = undefined, .materials_len = @intCast(materials.len), .skills = undefined, .skills_len = @intCast(skills.len) };
        @memcpy(activity.materials[0..materials.len], materials);
        @memcpy(activity.skills[0..skills.len], skills);
        fixture.job.activity_count += 1;
    }

    fn set(fixture: *Fixture, who: u32, skill: u32, level: u8) void {
        const index = std.sort.binarySearch(u32, fixture.job.skillSlice(), skill, orderU32).?;
        fixture.job.levels[who][index] = level;
    }

    fn table(fixture: *Fixture) ![]const u8 {
        var writer: Writer = .init(&fixture.buffer);
        try writeTable(&writer, &fixture.snapshot, &fixture.job);
        return writer.written();
    }
};

fn orderU32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

const static = struct {
    var fixture: Fixture = .{};
};

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, text, needle) != null;
}

test "who page: the invention chance, worked by hand" {
    // A Jaguar: 30% base, both sciences and encryption at 4: 0.3 × (1 + 8/30 + 4/40) = 41%.
    try testing.expectEqual(@as(u32, 410_000), chancePpm(300_000, 8, 4));
    // A cruiser: 26% base, all at 5: 0.26 × (1 + 10/30 + 5/40) = 37.9166...%.
    try testing.expectEqual(@as(u32, 379_166), chancePpm(260_000, 10, 5));
    try testing.expectEqual(@as(u32, 300_000), chancePpm(300_000, 0, 0));
    try testing.expectEqual(@as(u32, 1_000_000), chancePpm(1_000_000, 10, 5));
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("41.00", ppmText(&buffer, 410_000));
    try testing.expectEqualStrings("37.92", ppmText(&buffer, 379_166));
    try testing.expectEqualStrings("100.00", ppmText(&buffer, 1_000_000));
}

test "who page: tries and datacores for the copies the runs need, and none without a price" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(3);
    const activity = fixture.job.activityOf(.invented_from).?;
    // 25 runs need 3 copies of 10; at 41%, 3 / 0.41 = 7.317... tries, up to 7.32.
    var invented = inventedFor(&fixture.book, activity, 25, 410_000);
    try testing.expectEqual(@as(u64, 3), invented.copies);
    try testing.expectEqual(@as(u64, 732), invented.tries_hundredths);
    // Each try takes 2 × 100 ISK + 2 × 50 ISK: 300 ISK × 7.317... = 2,195.13 ISK.
    try testing.expectEqual(@as(?u64, 219_513), invented.cost);
    invented = inventedFor(&fixture.book, activity, 10, 1_000_000);
    try testing.expectEqual(@as(u64, 100), invented.tries_hundredths);
    try testing.expectEqual(@as(?u64, 30_000), invented.cost);
    fixture.job.activities[2].materials[0].type_id = 20173;
    invented = inventedFor(&fixture.book, activity, 10, 1_000_000);
    try testing.expectEqual(@as(?u64, null), invented.cost);
}

test "who page: the best chance names its character; one lacking a skill can't invent" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(3);
    const activity = fixture.job.activityOf(.invented_from).?;
    try testing.expectEqual(@as(?Best, null), bestChance(activity, &fixture.job));
    for ([_]u32{ 11445, 11452, 21791 }) |skill| fixture.set(1, skill, 4);
    for ([_]u32{ 11445, 11452 }) |skill| fixture.set(2, skill, 5);
    try testing.expectEqual(@as(?u32, null), chanceOf(activity, &fixture.job, 2));
    fixture.set(2, 21791, 1);
    // Cat: 0.3 × (1 + 10/30 + 1/40) = 40.75%; Bob: 41%.
    try testing.expectEqual(@as(?u32, 407_500), chanceOf(activity, &fixture.job, 2));
    try testing.expectEqual(Best{ .who = 1, .ppm = 410_000 }, bestChance(activity, &fixture.job).?);
    var writer: Writer = .init(&fixture.buffer);
    const cost = try writeInvention(&writer, &fixture.book, &fixture.job, 25, 100);
    try testing.expectEqual(@as(?u64, 219_513), cost);
    const text = writer.written();
    try testing.expect(has(text, "at a base chance of 30.00%, each success a copy of 10 runs."));
    try testing.expect(has(text, "Bob has the best chance, 41.00%."));
    try testing.expect(has(text, "25 runs need 3 copies: about 7.32 tries on average, each taking 2 Datacore - Mechanical Engineering, 2 Datacore - Minmatar Starship Engineering."));
    try testing.expect(has(text, "The datacores cost about 2,195.13 ISK at EVE&#39;s average prices; with them, all of it costs 2,196.13 ISK."));
}

test "who page: worth for the run and per hour, negative too, and none with a price missing" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(1);
    var plan: Plan = .{ .runs = 2, .made = 2, .cost_all = 1_000, .fee = 500 };
    // 2 × 500,000 ISK less 10 + 5 + 2,195.13 ISK, over 2 × 6,000 s.
    var worth = worthOf(&fixture.book, &fixture.snapshot, &plan, 219_513).?;
    try testing.expectEqual(@as(i128, 99_778_987), worth.run);
    try testing.expectEqual(@as(i128, 29_933_696), worth.hourly);
    plan.cost_all = 200_000_000;
    worth = worthOf(&fixture.book, &fixture.snapshot, &plan, 0).?;
    try testing.expectEqual(@as(i128, -100_000_500), worth.run);
    var writer: Writer = .init(&fixture.buffer);
    try writeWorth(&writer, &fixture.book, &fixture.snapshot, &plan, 0);
    try testing.expect(has(writer.written(), "-1,000,005.00 ISK for the run, -300,001.50 ISK an hour"));
    try testing.expectEqual(@as(?Worth, null), worthOf(&fixture.book, &fixture.snapshot, &plan, null));
    plan.unpriced = true;
    try testing.expectEqual(@as(?Worth, null), worthOf(&fixture.book, &fixture.snapshot, &plan, 0));
    plan.unpriced = false;
    plan.fee_unpriced = true;
    try testing.expectEqual(@as(?Worth, null), worthOf(&fixture.book, &fixture.snapshot, &plan, 0));
}

test "who page: the table, whoever misses least first, with free slots and missing skills" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(3);
    // Ann misses everything; Bob only Industry's level; Cat nothing.
    fixture.set(1, 3380, 0);
    fixture.set(1, 3402, 1);
    fixture.set(1, 3403, 2);
    fixture.set(1, 3404, 3);
    fixture.set(1, 11445, 1);
    for ([_]u32{ 3380, 3402, 11445 }) |skill| fixture.set(2, skill, 5);
    fixture.set(2, 3403, 2);
    fixture.set(2, 3404, 3);
    // Cat: Mass Production 4 and Laboratory Operation 1; 7 manufacturing jobs, more than allowed.
    fixture.set(2, by_hand.slot_skills[0].id, 4);
    fixture.set(2, by_hand.slot_skills[2].id, 1);
    fixture.job.slot_use[2].held = .{ 7, 1, 0 };
    fixture.job.slot_use[0].read = false;
    const text = try fixture.table();
    try testing.expect(has(text, "<th>Character</th><th>Make</th><th>Copy</th><th>Invent</th>"));
    try testing.expect(has(text, "<tr><td>Cat (0 manufacturing, 1 science free)</td><td>yes</td><td>yes</td><td>yes</td></tr>"));
    try testing.expect(has(text, "<tr><td>Bob (1 manufacturing, 1 science free)</td><td>Industry 0 of 1</td><td>Industry 0 of 1</td><td>yes</td></tr>"));
    try testing.expect(has(text, "<tr><td>Ann (jobs not read yet)</td><td>Industry 0 of 1</td><td>Industry 0 of 1</td><td>Skill 3402 0 of 1, Skill 3403 0 of 2, Skill 3404 0 of 3, Minmatar Starship Engineering 0 of 1</td></tr>"));
    const cat = std.mem.find(u8, text, "Cat (").?;
    const bob = std.mem.find(u8, text, "Bob (").?;
    try testing.expect(cat < bob and bob < std.mem.find(u8, text, "Ann (").?);
    // A skill that wasn't read is named as not checked.
    fixture.job.activities[0].skills[0].type_id = 9999;
    try testing.expect(has(try fixture.table(), "<td>Skill 9999 1, not checked</td>"));
    fixture.job.mine_ticked = false;
    try testing.expect(has(try fixture.table(), "Tick My characters"));
    fixture.job.who_count = 0;
    try testing.expect(has(try fixture.table(), "You have no characters yet."));
}

test "who page: the whole chain, how many can make each part, and the skills nobody has" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(3);
    fixture.set(1, 3380, 1);
    var writer: Writer = .init(&fixture.buffer);
    try writeChainWho(&writer, &fixture.book, &fixture.job, &.{587}, 587);
    try testing.expect(has(writer.written(), "<li>Rifter: 1 of 3</li>"));
    try testing.expect(has(writer.written(), "Each part can be made by one of your characters."));
    fixture.set(1, 3380, 0);
    writer = .init(&fixture.buffer);
    try writeChainWho(&writer, &fixture.book, &fixture.job, &.{ 587, 587 }, 587);
    try testing.expect(has(writer.written(), "<li>Rifter: 0 of 3</li>"));
    // Named twice by the parts, the skill is listed once.
    try testing.expect(has(writer.written(), "Skills none of your characters has yet: Industry 1.</p>"));
    var nobody: Nobody = .{};
    nobody.add(.{ .type_id = 3380, .level = 1 });
    nobody.add(.{ .type_id = 3380, .level = 4 });
    nobody.add(.{ .type_id = 3381, .level = 2 });
    try testing.expectEqual(@as(u16, 2), nobody.count);
    try testing.expectEqual(@as(u8, 4), nobody.skills[0].level);
}

test "who page: the most characters, each missing the most a cell names, fits the page" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(who_max);
    const text = try fixture.table();
    try testing.expectEqual(@as(usize, who_max), std.mem.count(u8, text, "<tr><td>") - 0);
    try testing.expect(text.len < 192 * 1024);
}
