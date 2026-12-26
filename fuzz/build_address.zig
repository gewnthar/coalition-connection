//! Fuzz target for the Build page's address (`cc.live.build_address.parse`) and what the
//! page works out from it (`cc.live.build_plan.compute`, `cc.live.build_page.render`).
//!
//! Each iteration builds an address from fields in any order, any of them sometimes named
//! twice: how many, an efficiency, a structure, rigs and tax as percents, a cargo hold,
//! each from values at their limits, past them, malformed or not digits; a search and a
//! system name from pieces (letters, spaces as "+" and "%20", a tab, a two-byte letter
//! escaped, a lone UTF-8 lead byte, broken escapes), sometimes past 64 bytes. The parser
//! The chain's fields come too: make and set (a button) with good and bad names, sw with
//! parts named twice, 0 or not digits, ume past its limit, and held. The parser
//! is checked against a model of the rules in its doc comment: a field missing or bad is
//! its default, the last of a field named twice counts, and a text too long, badly
//! escaped, not UTF-8 or with a control byte is refused and leaves none. Then the plan is
//! worked out for the Rifter's blueprint with random holdings and a random best
//! blueprint: no amount is below one a run, nothing missing exceeds what is needed, and
//! the page renders, the whole chain with it.
//!
//! The run fails with `error.LimitMissed` unless it reached each text outcome, the largest
//! quantity, and a structure of each kind. Every loop is bounded; a failing seed replays.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const address = cc.live.build_address;
const plan_type = cc.live.build_plan;
const page = cc.live.build_page;
const book_type = cc.industry.book;
const mine = cc.industry.mine;
const by_hand = cc.industry.by_hand;

pub const Error = error{ Mismatch, LimitMissed };

const text_max: u32 = 64;
const target_max: u32 = 2048;
const pieces = [_][]const u8{ "a", "Z", "7", "+", "%20", "%09", "%C3%A9", "%C3", "%zz", "%2", "%", "%26", " " };

const Number = struct { text: []const u8, value: ?u32 };
const quantities = [_]Number{ .{ .text = "1", .value = 1 }, .{ .text = "1000000", .value = 1_000_000 }, .{ .text = "1000001", .value = null }, .{ .text = "0", .value = null }, .{ .text = "-3", .value = null }, .{ .text = "12", .value = 12 }, .{ .text = "", .value = null }, .{ .text = "99999999999", .value = null } };
const efficiencies = [_]Number{ .{ .text = "0", .value = 0 }, .{ .text = "10", .value = 10 }, .{ .text = "11", .value = null }, .{ .text = "x", .value = null }, .{ .text = "", .value = null } };
const rigs = [_]Number{ .{ .text = "2.4", .value = 240 }, .{ .text = "20", .value = 2000 }, .{ .text = "20.01", .value = null }, .{ .text = "0.05", .value = 5 }, .{ .text = "1.", .value = null }, .{ .text = "1.234", .value = null } };
const taxes = [_]Number{ .{ .text = "10", .value = 1000 }, .{ .text = "10.01", .value = null }, .{ .text = "0.25", .value = 25 }, .{ .text = "abc", .value = null } };
const cargos = [_]Number{ .{ .text = "100000000", .value = 100_000_000 }, .{ .text = "100000001", .value = null }, .{ .text = "5000", .value = 5000 }, .{ .text = "0", .value = 0 } };
const modes = [_][]const u8{ "own", "all", "buy", "make", "" };
const parts = [_]Number{ .{ .text = "35", .value = 35 }, .{ .text = "34", .value = 34 }, .{ .text = "0", .value = null }, .{ .text = "2147483648", .value = null }, .{ .text = "x", .value = null }, .{ .text = "587", .value = 587 } };
const unowned = [_]Number{ .{ .text = "0", .value = 0 }, .{ .text = "10", .value = 10 }, .{ .text = "11", .value = null }, .{ .text = "", .value = null } };
const structures = [_][]const u8{ "npc_station", "raitaru", "azbel", "sotiyo", "athanor", "tatara", "keepstar", "" };

const Outcome = enum(u8) { accepted, refused };

const Counts = struct {
    iterations: u32 = 0,
    outcomes: [2]u32 = @splat(0),
    largest: u32 = 0,
    structures: [6]u32 = @splat(0),
    /// Addresses with a button pressed, and with a part switched.
    buttons: u32 = 0,
    switches: u32 = 0,
};

/// What the model expects of one address.
const Model = struct {
    ask: address.Ask = .{},
};

const Builder = struct {
    bytes: [target_max]u8 = undefined,
    len: u32 = 0,

    fn add(self: *Builder, text: []const u8) void {
        assert(self.len + text.len <= target_max);
        assert(text.len < target_max);
        @memcpy(self.bytes[self.len..][0..text.len], text);
        self.len += @intCast(text.len);
    }
};

/// The model's decode: "+" a space, "%XY" a byte; null for a broken escape.
fn decode(encoded: []const u8, out: *[target_max]u8) ?[]const u8 {
    assert(encoded.len <= target_max);
    var len: u32 = 0;
    var at: u32 = 0;
    while (at < encoded.len) : (len += 1) {
        assert(len <= at);
        switch (encoded[at]) {
            '+' => {
                out[len] = ' ';
                at += 1;
            },
            '%' => {
                if (at + 2 >= encoded.len) return null;
                out[len] = std.fmt.parseInt(u8, encoded[at + 1 .. at + 3], 16) catch return null;
                at += 3;
            },
            else => |byte| {
                out[len] = byte;
                at += 1;
            },
        }
    }
    return out[0..len];
}

/// The model's text field: decoded, trimmed of spaces, at most 64 bytes, UTF-8, no
/// control byte; else refused.
fn modelText(encoded: []const u8, out: *[text_max]u8, len: *u8, counts: *Counts) bool {
    assert(encoded.len <= target_max);
    len.* = 0;
    var buffer: [target_max]u8 = undefined;
    const ok = blk: {
        if (encoded.len > text_max * 3) break :blk false;
        const decoded = decode(encoded, &buffer) orelse break :blk false;
        const trimmed = std.mem.trim(u8, decoded, " ");
        if (trimmed.len > text_max or !std.unicode.utf8ValidateSlice(trimmed)) break :blk false;
        for (trimmed) |byte| if (byte < 0x20 or byte == 0x7f) break :blk false;
        @memcpy(out[0..trimmed.len], trimmed);
        len.* = @intCast(trimmed.len);
        break :blk true;
    };
    counts.outcomes[if (ok) 0 else 1] += 1;
    return ok;
}

fn addText(random: std.Random, builder: *Builder, scratch: *[target_max]u8) []const u8 {
    assert(builder.len + target_max / 4 <= target_max);
    const count = random.intRangeAtMost(u32, 0, if (random.boolean()) 70 else 12);
    var len: u32 = 0;
    var n: u32 = 0;
    while (n < count) : (n += 1) {
        const piece = pieces[random.uintLessThan(usize, pieces.len)];
        if (len + piece.len > target_max / 4) break;
        @memcpy(scratch[len..][0..piece.len], piece);
        len += @intCast(piece.len);
    }
    builder.add(scratch[0..len]);
    return scratch[0..len];
}

fn addNumber(random: std.Random, builder: *Builder, comptime list: []const Number) Number {
    assert(list.len > 0);
    assert(builder.len < target_max);
    const pick = list[random.uintLessThan(usize, list.len)];
    builder.add(pick.text);
    return pick;
}

/// Builds one field into the address and the model.
fn addField(random: std.Random, builder: *Builder, model: *Model, counts: *Counts) void {
    assert(builder.len + 300 <= target_max);
    var scratch: [target_max]u8 = undefined;
    const ask = &model.ask;
    switch (random.uintLessThan(u8, 14)) {
        0 => {
            builder.add("n=");
            const pick = addNumber(random, builder, &quantities);
            ask.quantity = if (pick.value) |value| @max(value, 1) else 1;
        },
        1 => {
            builder.add("me=");
            const pick = addNumber(random, builder, &efficiencies);
            ask.efficiency = if (pick.value) |value| @intCast(value) else null;
        },
        2 => {
            builder.add("at=");
            const name = structures[random.uintLessThan(usize, structures.len)];
            builder.add(name);
            ask.structure = std.meta.stringToEnum(by_hand.Structure, name) orelse .npc_station;
        },
        3 => {
            builder.add("rig=");
            ask.rigs_bp = addNumber(random, builder, &rigs).value orelse 0;
        },
        4 => {
            builder.add("tax=");
            ask.tax_bp = addNumber(random, builder, &taxes).value orelse 0;
        },
        5 => {
            builder.add("cargo=");
            ask.cargo_m3 = addNumber(random, builder, &cargos).value orelse 0;
        },
        6 => {
            builder.add("q=");
            ask.search_refused = !modelText(addText(random, builder, &scratch), &ask.search, &ask.search_len, counts);
        },
        7 => {
            builder.add("sys=");
            ask.system_refused = !modelText(addText(random, builder, &scratch), &ask.system, &ask.system_len, counts);
        },
        8, 9 => addMode(random, builder, ask),
        10 => {
            builder.add("sw=");
            const part = addNumber(random, builder, &parts).value orelse return;
            modelSwitch(ask, part);
        },
        11 => {
            builder.add("ume=");
            ask.efficiency_unowned = @intCast(addNumber(random, builder, &unowned).value orelse 0);
        },
        12 => {
            const skip = random.boolean();
            builder.add(if (skip) "held=skip" else "held=use");
            ask.use_held = !skip;
        },
        else => builder.add(if (random.boolean()) "other=1" else "noequals"),
    }
}

fn addMode(random: std.Random, builder: *Builder, ask: *address.Ask) void {
    assert(builder.len + 16 <= target_max);
    assert(modes.len == 5);
    const set = random.boolean();
    builder.add(if (set) "set=" else "make=");
    const at = random.uintLessThan(usize, modes.len);
    builder.add(modes[at]);
    const mode: ?address.Mode = if (at < 3) @fromBackingInt(@intCast(at)) else null;
    if (set) {
        if (mode) |chosen| {
            ask.mode = chosen;
            ask.mode_set = true;
        }
    } else if (!ask.mode_set) ask.mode = mode orelse .owned;
}

/// The model's switches: a plain sorted list, each part once, at most the limit.
fn modelSwitch(ask: *address.Ask, part: u32) void {
    assert(part > 0);
    assert(ask.switched_count <= address.switched_max);
    for (ask.switched[0..ask.switched_count]) |known| if (known == part) return;
    if (ask.switched_count == address.switched_max) return;
    var at: u32 = ask.switched_count;
    while (at > 0 and ask.switched[at - 1] > part) : (at -= 1) ask.switched[at] = ask.switched[at - 1];
    ask.switched[at] = part;
    ask.switched_count += 1;
}

fn check(parsed: *const address.Ask, model: *const address.Ask) Error!void {
    assert(model.quantity >= 1);
    assert(parsed.quantity >= 1);
    if (parsed.product != model.product or parsed.quantity != model.quantity) return error.Mismatch;
    if (parsed.efficiency != model.efficiency or parsed.structure != model.structure) return error.Mismatch;
    if (parsed.rigs_bp != model.rigs_bp or parsed.tax_bp != model.tax_bp or parsed.cargo_m3 != model.cargo_m3) return error.Mismatch;
    if (parsed.search_refused != model.search_refused or !std.mem.eql(u8, parsed.searchSlice(), model.searchSlice())) return error.Mismatch;
    if (parsed.system_refused != model.system_refused or !std.mem.eql(u8, parsed.systemSlice(), model.systemSlice())) return error.Mismatch;
    if (parsed.mode != model.mode or parsed.mode_set != model.mode_set or parsed.use_held != model.use_held) return error.Mismatch;
    if (parsed.efficiency_unowned != model.efficiency_unowned) return error.Mismatch;
    if (!std.mem.eql(u32, parsed.switchedSlice(), model.switchedSlice())) return error.Mismatch;
}

const World = struct {
    book: book_type.Book = .{},
    snapshot: plan_type.Snapshot = undefined,
    mine_ask: mine.Ask = .{},
    job: mine.Job = undefined,
    plan: plan_type.Plan = .{},
    planner: cc.industry.planner.Planner = .{},
    buffer: [256 * 1024]u8 = undefined,
};

var world: World = .{};

fn setUpBook() void {
    world.book.clear();
    world.book.stamp = 1;
    _ = world.book.addRecipe(&book_type.rifter_row) catch unreachable;
    const items = [_]book_type.Item{
        book_type.testItem(34, 18, "Tritanium", 10_000, 500, 450),
        book_type.testItem(35, 18, "Pyerite", 10_000, null, 900),
        book_type.testItem(36, 18, "Mexallon", null, 8_000, 5_000),
        book_type.testItem(37, 18, "Isogen", 10_000, 2_000, null),
        book_type.testItem(587, 25, "Rifter", 2_500_000_000, 50_000_000, 40_000_000),
    };
    for (&items) |*item| world.book.addItem(item) catch unreachable;
    world.snapshot.take(&world.book, world.book.recipeOf(587).?);
}

/// Works out the plan for the parsed address with random holdings, and renders it.
fn plan(random: std.Random, ask: *const address.Ask) Error!void {
    assert(ask.quantity >= 1);
    assert(world.book.recipe_count == 1);
    world.snapshot.askOf(ask, &world.mine_ask);
    world.job.init(1, &world.mine_ask);
    world.job.done = true;
    world.job.who_count = 1;
    world.job.who[0] = .{ .id = 90000001, .name = undefined, .name_len = 3, .shown = true };
    @memcpy(world.job.who[0].name[0..3], "Ann");
    world.job.inventory_ticked = random.boolean();
    world.job.mine_ticked = random.boolean();
    world.job.levels[0] = @splat(random.uintAtMost(u8, 5));
    for (&world.job.held) |*held| held.* = if (random.boolean()) random.uintAtMost(u64, 100_000_000_000) else 0;
    if (random.boolean()) world.job.best = .{ .character_id = 90000001, .runs = random.intRangeAtMost(i32, -1, 300), .efficiency = random.uintAtMost(u8, 10) };
    plan_type.compute(&world.book, &world.snapshot, ask, &world.job, &world.plan) catch return;
    const result = &world.plan;
    if (result.cost_missing > result.cost_all or result.volume_missing > result.volume_all) return error.Mismatch;
    for (result.lines[0..result.count]) |*line| {
        if (line.needed < result.runs or line.missing() > line.needed) return error.Mismatch;
    }
    const view: page.View = .{ .book = &world.book, .snapshot = &world.snapshot, .job = &world.job, .planner = &world.planner };
    const written = page.render(&world.buffer, ask, &view);
    if (written.len == 0 or !std.mem.endsWith(u8, written, "</html>\n")) return error.Mismatch;
    const chained = std.mem.find(u8, written, "The whole chain") != null;
    if (!chained and std.mem.find(u8, written, "more to show than it can hold") == null) return error.Mismatch;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    var builder: Builder = .{};
    var model: Model = .{};
    const product = random.boolean();
    builder.add(if (product) "/build/587" else "/build");
    model.ask.product = if (product) 587 else 0;
    const fields = random.uintAtMost(u32, 6);
    var n: u32 = 0;
    while (n < fields) : (n += 1) {
        builder.add(if (n == 0) "?" else "&");
        addField(random, &builder, &model, counts);
    }
    // A button pressed drops every switch.
    if (model.ask.mode_set) model.ask.switched_count = 0;
    var parsed: address.Ask = .{};
    address.parse(builder.bytes[0..builder.len], &parsed);
    check(&parsed, &model.ask) catch |err| {
        std.debug.print("fuzz build_address: {s}\n", .{builder.bytes[0..builder.len]});
        return err;
    };
    if (parsed.quantity == 1_000_000) counts.largest += 1;
    if (parsed.mode_set) counts.buttons += 1;
    if (parsed.switched_count > 0) counts.switches += 1;
    counts.structures[@backingInt(parsed.structure)] += 1;
    if (product) try plan(random, &parsed);
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xb017_d0b0_b017_d0b0);
    const random = prng.random();
    var counts: Counts = .{};
    setUpBook();
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz build_address: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz build_address: seed={d} outcomes={any} largest={d} structures={any}\n", .{ seed, counts.outcomes, counts.largest, counts.structures });
    for (counts.outcomes) |count| if (count == 0) return error.LimitMissed;
    for (counts.structures) |count| if (count == 0) return error.LimitMissed;
    if (counts.largest == 0 or counts.buttons == 0 or counts.switches == 0) return error.LimitMissed;
}
