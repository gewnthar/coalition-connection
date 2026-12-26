//! Fuzz target for the planets readers (`cc.esi.planets`): the answers of GET
//! /characters/{id}/planets and GET /characters/{id}/planets/{planet_id}.
//!
//! Each iteration draws a list of colonies or a colony's layout from a model: colonies
//! with every planet type, level and date; pins with or without contents, an extractor (its
//! heads skipped), a factory's schematic given either way, and the members the reader skips
//! (owner, pin counts, positions, links, routes, an unknown member), in any order, with
//! space anywhere JSON allows. Written clean, the reader must give back exactly the model.
//! Then the same answer is broken one way: a named fault (a colony or pin past the limit,
//! contents past a pin's limit, a planet type ESI doesn't name, a level past 5, a field
//! missing, a colony or pin given twice, an extractor given in part, two schematics that
//! disagree) must give its named error, and a cut at any byte or one byte changed must
//! give an error or a result inside every bound.
//!
//! The run fails with `error.LimitMissed` unless answers were read clean and each named
//! fault came up. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const planets = cc.esi.planets;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { colonies_many, planet_type, level, colony_field, colony_twice, pins_many, contents_many, pin_twice, extractor_part, schematics };

const fault_count = std.enums.values(Fault).len;
/// The largest answer: a layout past the pin limit, each pin with its members.
const body_size_max: u32 = 64 * 1024;
/// Pins a clean layout holds at most. Reason: enough to reach every shape, few enough to
/// run often; the fault draws `pins_max + 1`.
const pins_drawn_max: u32 = 12;
/// Contents a clean pin holds at most.
const contents_drawn_max: u32 = 6;

const Counts = struct {
    iterations: u32 = 0,
    clean: u32 = 0,
    faults: [fault_count]u32 = @splat(0),
    broken: u32 = 0,
};

const State = struct {
    colonies: [planets.colonies_max + 1]planets.Colony = undefined,
    colonies_count: u32 = 0,
    layout: planets.Layout = .{},
    body: [body_size_max]u8 = undefined,
    out_colonies: [planets.colonies_max]planets.Colony = undefined,
    out_layout: planets.Layout = .{},
};

const W = std.Io.Writer;

fn space(random: std.Random, w: *W) W.Error!void {
    if (random.uintLessThan(u8, 4) == 0) try w.writeAll(" \n\t");
    assert(w.end <= w.buffer.len);
}

/// A date as ESI writes it, now and then with a fraction of seconds.
fn writeDate(random: std.Random, w: *W, unix: i64) W.Error!void {
    assert(unix >= 0);
    const days: u47 = @intCast(@divFloor(unix, 86_400));
    const epoch_day: std.time.epoch.EpochDay = .{ .day = days };
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const seconds: u32 = @intCast(@mod(unix, 86_400));
    try w.print("\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1, seconds / 3600, (seconds / 60) % 60, seconds % 60 });
    if (random.boolean()) try w.writeAll(".123");
    try w.writeAll("Z\"");
}

fn drawColonies(random: std.Random, state: *State, count: u32) void {
    assert(count <= planets.colonies_max + 1);
    for (state.colonies[0..count], 0..) |*colony, index| colony.* = .{
        .planet_id = 40_000_000 + @as(u32, @intCast(index)) * 7 + random.uintLessThan(u32, 7),
        .planet_type = random.enumValue(planets.PlanetType),
        .system_id = 1 + random.uintLessThan(u32, cc.esi.route.id_max),
        .level = random.uintLessThan(u8, planets.level_max + 1),
        .last_update = random.intRangeLessThan(i64, 0, 4_000_000_000),
    };
    state.colonies_count = count;
    assert(state.colonies_count == count);
}

/// The list as ESI writes it; `fault` breaks one colony, the last.
fn writeColonies(random: std.Random, w: *W, state: *const State, fault: ?Fault) W.Error!void {
    assert(state.colonies_count <= planets.colonies_max + 1);
    try w.writeByte('[');
    for (state.colonies[0..state.colonies_count], 0..) |*colony, index| {
        if (index > 0) try w.writeByte(',');
        try space(random, w);
        const last = index + 1 == state.colonies_count;
        const broken = if (last) fault else null;
        try w.writeAll("{\"owner_id\":90000001,");
        if (broken != .colony_field) {
            try w.writeAll("\"last_update\":");
            try writeDate(random, w, colony.last_update);
            try w.writeByte(',');
        }
        const planet = if (broken == .colony_twice and index > 0) state.colonies[0].planet_id else colony.planet_id;
        const level: u8 = if (broken == .level) planets.level_max + 1 else colony.level;
        try w.print("\"num_pins\":3,\"planet_id\":{d},\"upgrade_level\":{d},", .{ planet, level });
        try space(random, w);
        try w.print("\"planet_type\":\"{s}\",\"solar_system_id\":{d}}}", .{ if (broken == .planet_type) "shattered" else @tagName(colony.planet_type), colony.system_id });
    }
    try w.writeByte(']');
}

fn drawLayout(random: std.Random, layout: *planets.Layout, pins: u32, contents: u32) void {
    assert(pins <= planets.pins_max + 1 and contents <= planets.contents_max + 1);
    layout.pins_count = @min(pins, planets.pins_max);
    layout.contents_count = 0;
    for (layout.pins[0..layout.pins_count], 0..) |*pin, index| {
        const extractor = random.uintLessThan(u8, 3) == 0;
        const factory = !extractor and random.boolean();
        // The last pin holds what was asked; the rest a few, none in a layout at the pin limit.
        const few: u32 = if (pins > pins_drawn_max) 0 else random.uintLessThan(u32, contents_drawn_max + 1);
        const held: u32 = if (index + 1 == layout.pins_count) contents else few;
        const kept: u32 = @min(held, planets.contents_max, planets.layout_contents_max - layout.contents_count);
        pin.* = .{
            .pin_id = 1_000_000_000 + index * 3 + random.uintLessThan(u64, 3),
            .type_id = 2400 + random.uintLessThan(u32, 100),
            .schematic_id = if (factory) 65 + random.uintLessThan(u32, 70) else 0,
            .last_cycle_start = if (factory and random.boolean()) random.intRangeLessThan(i64, 0, 4_000_000_000) else null,
            .product_type_id = if (extractor) 2260 + random.uintLessThan(u32, 50) else 0,
            .cycle_s = if (extractor) 1 + random.uintLessThan(u32, planets.cycle_max_s) else 0,
            .qty_per_cycle = if (extractor) random.uintLessThan(u32, planets.qty_max + 1) else 0,
            .expiry = if (extractor or random.uintLessThan(u8, 5) == 0) random.intRangeLessThan(i64, 0, 4_000_000_000) else null,
            .contents_at = @intCast(layout.contents_count),
            .contents_count = @intCast(kept),
        };
        for (0..kept) |at| layout.contents[layout.contents_count + at] = .{ .type_id = 2000 + @as(u32, @intCast(at)), .amount = random.uintLessThan(u64, planets.amount_max + 1) };
        layout.contents_count += @intCast(kept);
    }
    assert(layout.contents_count <= planets.layout_contents_max);
}

/// One pin as ESI writes it; `fault` breaks it.
fn writePin(random: std.Random, w: *W, layout: *const planets.Layout, pin: *const planets.Pin, extra: u32, fault: ?Fault) W.Error!void {
    assert(extra <= 1);
    try w.print("{{\"latitude\":1.25,\"longitude\":-0.5,\"pin_id\":{d},\"type_id\":{d}", .{ pin.pin_id, pin.type_id });
    if (pin.schematic_id != 0) {
        // Given as schematic_id, as factory_details, or both: a fault makes the two disagree.
        const way: u8 = if (fault == .schematics) 2 else random.uintLessThan(u8, 3);
        const other = if (fault == .schematics) pin.schematic_id + 1 else pin.schematic_id;
        if (way != 1) try w.print(",\"schematic_id\":{d}", .{pin.schematic_id});
        if (way != 0) try w.print(",\"factory_details\":{{\"schematic_id\":{d}}}", .{other});
    }
    if (pin.last_cycle_start) |at| {
        try w.writeAll(",\"last_cycle_start\":");
        try writeDate(random, w, at);
    }
    if (pin.expiry) |at| {
        try w.writeAll(",\"expiry_time\":");
        try writeDate(random, w, at);
    }
    if (pin.product_type_id != 0) {
        try w.print(",\"extractor_details\":{{\"heads\":[{{\"head_id\":0,\"latitude\":1,\"longitude\":2}}],\"head_radius\":0.01,\"cycle_time\":{d}", .{pin.cycle_s});
        if (fault != .extractor_part) try w.print(",\"product_type_id\":{d}", .{pin.product_type_id});
        try w.print(",\"qty_per_cycle\":{d}}}", .{pin.qty_per_cycle});
    }
    const contents = layout.contentsOf(pin);
    if (contents.len > 0 or extra > 0 or random.boolean()) {
        try w.writeAll(",\"contents\":[");
        for (contents, 0..) |content, index| {
            if (index > 0) try w.writeByte(',');
            try space(random, w);
            try w.print("{{\"amount\":{d},\"type_id\":{d}}}", .{ content.amount, content.type_id });
        }
        if (extra > 0) try w.print("{s}{{\"amount\":1,\"type_id\":9999}}", .{if (contents.len > 0) "," else ""});
        try w.writeByte(']');
    }
    try w.writeAll(",\"unknown\":{\"a\":[1,2]}}");
}

/// The layout as ESI writes it; `fault` breaks it.
fn writeLayout(random: std.Random, w: *W, layout: *const planets.Layout, fault: ?Fault) W.Error!void {
    assert(layout.pins_count <= planets.pins_max);
    try w.writeAll("{\"links\":[{\"destination_pin_id\":2,\"link_level\":0,\"source_pin_id\":1}],");
    try space(random, w);
    try w.writeAll("\"pins\":[");
    const pins = layout.pinsSlice();
    for (pins, 0..) |*pin, index| {
        if (index > 0) try w.writeByte(',');
        try space(random, w);
        const breaks = index + 1 == pins.len;
        const extra: u32 = if (breaks and fault == .contents_many) 1 else 0;
        try writePin(random, w, layout, pin, extra, if (breaks) fault else null);
    }
    if (fault == .pins_many) try w.print(",{{\"pin_id\":1,\"type_id\":2}}", .{});
    if (fault == .pin_twice and pins.len > 0) try w.print(",{{\"pin_id\":{d},\"type_id\":2}}", .{pins[0].pin_id});
    try w.writeAll("],\"routes\":[{\"content_type_id\":2268,\"destination_pin_id\":2,\"quantity\":3000.0,\"route_id\":9,\"source_pin_id\":1,\"waypoints\":[3]}]}");
}

fn expectedError(fault: Fault) planets.ParseError {
    return switch (fault) {
        .colonies_many => error.ColoniesTooMany,
        .planet_type => error.PlanetTypeInvalid,
        .level => error.NumberInvalid,
        .colony_field, .extractor_part, .schematics => error.FieldInvalid,
        .colony_twice, .pin_twice => error.Repeated,
        .pins_many => error.PinsTooMany,
        .contents_many => error.ContentsTooMany,
    };
}

fn sameColony(a: *const planets.Colony, b: *const planets.Colony) bool {
    return a.planet_id == b.planet_id and a.planet_type == b.planet_type and a.system_id == b.system_id and
        a.level == b.level and a.last_update == b.last_update;
}

fn samePin(a: *const planets.Pin, b: *const planets.Pin) bool {
    return a.pin_id == b.pin_id and a.type_id == b.type_id and a.schematic_id == b.schematic_id and
        a.last_cycle_start == b.last_cycle_start and a.product_type_id == b.product_type_id and a.cycle_s == b.cycle_s and
        a.qty_per_cycle == b.qty_per_cycle and a.expiry == b.expiry and a.contents_count == b.contents_count;
}

/// A result read from a broken answer: inside every bound.
fn checkBounds(state: *const State, colonies: bool, count: u32) Error!void {
    if (colonies) {
        if (count > planets.colonies_max) return error.Mismatch;
        for (state.out_colonies[0..count]) |*colony| {
            if (colony.planet_id == 0 or colony.level > planets.level_max) return error.Mismatch;
        }
        return;
    }
    const layout = &state.out_layout;
    if (layout.pins_count > planets.pins_max or layout.contents_count > planets.layout_contents_max) return error.Mismatch;
    for (layout.pinsSlice()) |*pin| {
        if (pin.pin_id == 0 or pin.type_id == 0 or pin.contents_count > planets.contents_max) return error.Mismatch;
        if (pin.cycle_s > planets.cycle_max_s or pin.qty_per_cycle > planets.qty_max) return error.Mismatch;
        for (layout.contentsOf(pin)) |content| if (content.amount > planets.amount_max) return error.Mismatch;
    }
}

/// Reads `body` as a list or a layout: the colonies' count, or an error.
fn read(state: *State, colonies: bool, body: []const u8) planets.ParseError!u32 {
    if (colonies) return try planets.parseColonies(body, &state.out_colonies);
    try planets.parseLayout(body, &state.out_layout);
    return state.out_layout.pins_count;
}

fn step(random: std.Random, state: *State, counts: *Counts) Error!void {
    const colonies = random.boolean();
    const fault: ?Fault = if (random.uintLessThan(u8, 3) == 0) random.enumValue(Fault) else null;
    const fits = if (fault) |f| (@backingInt(f) <= @backingInt(Fault.colony_twice)) == colonies else true;
    const used = if (fits) fault else null;
    var w: W = .fixed(&state.body);
    if (colonies) {
        const count: u32 = if (used == .colonies_many) planets.colonies_max + 1 else if (used != null) 2 + random.uintLessThan(u32, planets.colonies_max - 1) else random.uintLessThan(u32, planets.colonies_max + 1);
        drawColonies(random, state, count);
        writeColonies(random, &w, state, used) catch return error.Mismatch;
    } else {
        const contents: u32 = if (used == .contents_many) planets.contents_max else if (used == .pins_many) 0 else random.uintLessThan(u32, contents_drawn_max + 1);
        const pins: u32 = if (used == .pins_many) planets.pins_max else if (used != null) 2 + random.uintLessThan(u32, pins_drawn_max - 1) else random.uintLessThan(u32, pins_drawn_max + 1);
        drawLayout(random, &state.layout, pins, contents);
        // A fault needs the shape it breaks: an extractor, or a factory.
        if (used == .extractor_part) state.layout.pins[state.layout.pins_count - 1].product_type_id = 2268;
        if (used == .extractor_part) state.layout.pins[state.layout.pins_count - 1].cycle_s = 60;
        if (used == .schematics) state.layout.pins[state.layout.pins_count - 1].schematic_id = 65;
        writeLayout(random, &w, &state.layout, used) catch return error.Mismatch;
    }
    const body = w.buffered();
    if (used) |f| {
        counts.faults[@backingInt(f)] += 1;
        const got = read(state, colonies, body);
        if (got) |_| return error.Mismatch else |err| if (err != expectedError(f)) return error.Mismatch;
        return;
    }
    const count = read(state, colonies, body) catch return error.Mismatch;
    if (colonies) {
        if (count != state.colonies_count) return error.Mismatch;
        for (state.colonies[0..count], state.out_colonies[0..count]) |*a, *b| if (!sameColony(a, b)) return error.Mismatch;
    } else {
        if (state.out_layout.pins_count != state.layout.pins_count or state.out_layout.contents_count != state.layout.contents_count) return error.Mismatch;
        for (state.layout.pinsSlice(), state.out_layout.pinsSlice()) |*a, *b| {
            if (!samePin(a, b)) return error.Mismatch;
            for (state.layout.contentsOf(a), state.out_layout.contentsOf(b)) |x, y| if (x.type_id != y.type_id or x.amount != y.amount) return error.Mismatch;
        }
    }
    counts.clean += 1;
    // Broken: cut at any byte, or one byte changed.
    var copy: [body_size_max]u8 = undefined;
    @memcpy(copy[0..body.len], body);
    var length = body.len;
    if (random.boolean()) length = random.uintLessThan(usize, body.len) else copy[random.uintLessThan(usize, body.len)] = random.int(u8);
    if (read(state, colonies, copy[0..length])) |got| try checkBounds(state, colonies, got) else |_| {}
    counts.broken += 1;
}

pub fn run(seed: u64) Error!void {
    const static = struct {
        var state: State = .{};
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0x9a1e_7c05);
    const random = prng.random();
    var counts: Counts = .{};
    const iterations = cc.constants.fuzz_iterations_max / 8;
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        try step(random, &static.state, &counts);
    }
    if (counts.clean == 0 or counts.broken == 0) return error.LimitMissed;
    for (counts.faults) |fault| if (fault == 0) return error.LimitMissed;
    std.debug.print("fuzz planets: {d} iterations, {d} clean, {d} broken\n", .{ counts.iterations, counts.clean, counts.broken });
}
