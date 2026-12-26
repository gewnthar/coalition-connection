//! A character's planet colonies (roadmap core 75): bounded parsers for ESI's list of
//! colonies and for one colony's layout.
//!
//! Job:
//!   Read GET /characters/{id}/planets into at most `colonies_max` colonies, and GET
//!   /characters/{id}/planets/{planet_id} into at most `pins_max` pins with at most
//!   `contents_max` kinds of contents each and `layout_contents_max` in all, keeping only what the planets page and its
//!   alerts need: a colony's planet, type, system, command center level and last update;
//!   a pin's type, contents, extractor (product, cycle, amount a cycle, end) and factory
//!   (schematic, last cycle start). Links, routes, positions and heads are skipped. More
//!   than a bound allows is refused by name, never cut: ESI is outside data, so nothing
//!   here asserts on it.
//!
//! Inputs:
//!   ESI's answer bodies (untrusted).
//!
//! Outputs:
//!   Parsed colonies and layouts, or one of `ParseError`.
//!
//! Limits (src/constants.zig):
//!   planets_colonies_max, planets_pins_max, planets_contents_max,
//!   planets_layout_contents_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("../sso/json.zig");
const route = @import("route.zig");
const parts = @import("character_parts.zig");
const by_hand = @import("../industry/by_hand.zig");

pub const colonies_max = constants.planets_colonies_max;
pub const pins_max = constants.planets_pins_max;
pub const contents_max = constants.planets_contents_max;
pub const layout_contents_max = constants.planets_layout_contents_max;
pub const PlanetType = by_hand.PlanetType;

/// The highest command center level. Reason: EVE's go 0 to 5.
pub const level_max: u8 = 5;
/// The largest amount of one item kept. Reason: a launchpad holds 10,000 m³, and the
/// smallest planetary item is 0.005 m³: two million; room to spare.
pub const amount_max: u64 = 1_000_000_000_000;
/// The longest extractor cycle kept, in seconds. Reason: EVE's longest is a day; room for a
/// change.
pub const cycle_max_s: u32 = 7 * 86_400;
/// The largest amount an extractor takes out a cycle. Reason: tens of thousands in EVE.
pub const qty_max: u32 = 100_000_000;

/// Members one object may have, known or not. Reason: ESI's objects here have at most ten.
const members_max: u32 = 32;

comptime {
    assert(colonies_max >= 6 and pins_max <= std.math.maxInt(u16));
    assert(contents_max <= std.math.maxInt(u8) and layout_contents_max <= std.math.maxInt(u16));
    assert(layout_contents_max >= contents_max and layout_contents_max <= pins_max * contents_max);
}

pub const ParseError = error{
    /// Not UTF-8, not JSON of the expected shape, or a value of the wrong type.
    AnswerSyntax,
    /// A required member missing, or a member given twice.
    FieldInvalid,
    /// An object with more than `members_max` members.
    MembersTooMany,
    /// A planet, system, pin, type or schematic ID outside its range.
    IdInvalid,
    /// A level, amount, cycle or quantity outside its range.
    NumberInvalid,
    /// A planet type ESI's spec doesn't name.
    PlanetTypeInvalid,
    /// A date that isn't "YYYY-MM-DDTHH:MM:SSZ".
    DateInvalid,
    /// More than `colonies_max` colonies.
    ColoniesTooMany,
    /// More than `pins_max` pins in a colony.
    PinsTooMany,
    /// More than `contents_max` kinds of contents in a pin, or `layout_contents_max` in a
    /// colony.
    ContentsTooMany,
    /// A colony or pin given twice.
    Repeated,
};

pub const Colony = struct {
    planet_id: u32,
    planet_type: PlanetType,
    system_id: u32,
    level: u8,
    /// When EVE last worked the colony out: when its pilot last opened it. Unix seconds.
    last_update: i64,
};

pub const Content = struct {
    type_id: u32,
    amount: u64,
};

pub const Pin = struct {
    pin_id: u64,
    type_id: u32,
    /// A factory's schematic; 0 for none.
    schematic_id: u32 = 0,
    /// A factory's last cycle start, Unix seconds; null for none.
    last_cycle_start: ?i64 = null,
    /// An extractor's product; 0 for none.
    product_type_id: u32 = 0,
    cycle_s: u32 = 0,
    qty_per_cycle: u32 = 0,
    /// An extractor's end, Unix seconds; null for none.
    expiry: ?i64 = null,
    /// Where its contents start in the layout's contents, and how many.
    contents_at: u16 = 0,
    contents_count: u8 = 0,
};

pub const Layout = struct {
    pins_count: u32 = 0,
    contents_count: u32 = 0,
    pins: [pins_max]Pin = undefined,
    contents: [layout_contents_max]Content = undefined,

    pub fn pinsSlice(layout: *const Layout) []const Pin {
        assert(layout.pins_count <= pins_max);
        assert(layout.contents_count <= layout_contents_max);
        return layout.pins[0..layout.pins_count];
    }

    pub fn contentsOf(layout: *const Layout, pin: *const Pin) []const Content {
        assert(pin.contents_count <= contents_max);
        assert(@as(u32, pin.contents_at) + pin.contents_count <= layout.contents_count);
        return layout.contents[pin.contents_at..][0..pin.contents_count];
    }
};

/// The fields the list's parser requires, for tools/esi_spec_check.zig.
pub const colonies_spec_fields = [_][]const u8{ "planet_id", "planet_type", "solar_system_id", "upgrade_level", "last_update" };

/// The fields the layout's parser reads, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const layout_spec_fields = [_][]const u8{
    "pins.pin_id",                       "pins.type_id",                         "pins.contents.type_id",
    "pins.contents.amount",              "pins.expiry_time",                     "pins.last_cycle_start",
    "pins.schematic_id",                 "pins.factory_details.schematic_id",    "pins.extractor_details.product_type_id",
    "pins.extractor_details.cycle_time", "pins.extractor_details.qty_per_cycle",
};

fn begin(body: []const u8) ParseError!json.Reader {
    if (body.len >= std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(body)) return error.AnswerSyntax;
    const reader: json.Reader = .init(body);
    assert(reader.at == 0);
    assert(reader.text.len == body.len);
    return reader;
}

/// The next member's field, `.unknown` (its value skipped) for one `Field` doesn't name,
/// or null at the object's end.
fn nextMember(comptime Field: type, reader: *json.Reader, members: u32) ParseError!?Field {
    assert(members <= members_max);
    assert(reader.at > 0);
    var name: [32]u8 = undefined;
    const len = (reader.member(members == 0, &name) catch return error.AnswerSyntax) orelse return null;
    if (members == members_max) return error.MembersTooMany;
    const field: ?Field = if (len <= name.len) std.meta.stringToEnum(Field, name[0..len]) else null;
    if (field) |known| if (known != .unknown) return known;
    reader.skip() catch return error.AnswerSyntax;
    return .unknown;
}

fn mark(seen: *u16, bit: u4) ParseError!void {
    const flag = @as(u16, 1) << bit;
    assert(bit < 12);
    if (seen.* & flag != 0) return error.FieldInvalid;
    seen.* |= flag;
    assert(seen.* & flag != 0);
}

fn readInt(reader: *json.Reader, min: i64, max: i64, invalid: ParseError) ParseError!i64 {
    assert(min <= max);
    const start = reader.at;
    const value = reader.integer() catch return error.AnswerSyntax;
    assert(reader.at > start);
    if (value < min or value > max) return invalid;
    return value;
}

fn readId(reader: *json.Reader) ParseError!u32 {
    const value = try readInt(reader, 1, route.id_max, error.IdInvalid);
    assert(value >= 1);
    assert(value <= route.id_max);
    return @intCast(value);
}

fn readDate(reader: *json.Reader) ParseError!i64 {
    if (!reader.atString()) return error.AnswerSyntax;
    var text: [32]u8 = undefined;
    const len = reader.string(&text) catch return error.AnswerSyntax;
    if (len > text.len) return error.DateInvalid;
    const result = parts.parseDate(text[0..len]) catch return error.DateInvalid;
    assert(len >= 20 and len <= text.len);
    assert(result >= 0);
    return result;
}

fn readPlanetType(reader: *json.Reader) ParseError!PlanetType {
    if (!reader.atString()) return error.AnswerSyntax;
    var text: [16]u8 = undefined;
    const len = reader.string(&text) catch return error.AnswerSyntax;
    if (len > text.len) return error.PlanetTypeInvalid;
    const result = std.meta.stringToEnum(PlanetType, text[0..len]) orelse return error.PlanetTypeInvalid;
    assert(len >= 3 and len <= text.len);
    assert(std.mem.eql(u8, @tagName(result), text[0..len]));
    return result;
}

/// Reads GET /characters/{id}/planets into `out`; returns how many colonies.
pub fn parseColonies(body: []const u8, out: *[colonies_max]Colony) ParseError!u8 {
    var reader = try begin(body);
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u8 = 0;
    while (count <= colonies_max) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == colonies_max) return error.ColoniesTooMany;
        out[count] = try parseColony(&reader);
        for (out[0..count]) |*earlier| {
            if (earlier.planet_id == out[count].planet_id) return error.Repeated;
        }
    } else unreachable;
    reader.end() catch return error.AnswerSyntax;
    assert(count <= colonies_max);
    assert(count == 0 or out[count - 1].planet_id >= 1);
    return count;
}

fn parseColony(reader: *json.Reader) ParseError!Colony {
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { planet_id, planet_type, solar_system_id, upgrade_level, last_update, unknown };
    var colony: Colony = .{ .planet_id = 0, .planet_type = .barren, .system_id = 0, .level = 0, .last_update = 0 };
    var seen: u16 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, reader, members)) |field| : (members += 1) {
        switch (field) {
            .planet_id => {
                try mark(&seen, 0);
                colony.planet_id = try readId(reader);
            },
            .planet_type => {
                try mark(&seen, 1);
                colony.planet_type = try readPlanetType(reader);
            },
            .solar_system_id => {
                try mark(&seen, 2);
                colony.system_id = try readId(reader);
            },
            .upgrade_level => {
                try mark(&seen, 3);
                colony.level = @intCast(try readInt(reader, 0, level_max, error.NumberInvalid));
            },
            .last_update => {
                try mark(&seen, 4);
                colony.last_update = try readDate(reader);
            },
            .unknown => {},
        }
    }
    if (seen != 0b1_1111) return error.FieldInvalid;
    assert(colony.planet_id >= 1 and colony.system_id >= 1);
    assert(colony.level <= level_max);
    return colony;
}

/// Reads GET /characters/{id}/planets/{planet_id} into `out`: its pins and their contents.
pub fn parseLayout(body: []const u8, out: *Layout) ParseError!void {
    var reader = try begin(body);
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { pins, unknown };
    out.pins_count = 0;
    out.contents_count = 0;
    var seen: u16 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, &reader, members)) |field| : (members += 1) {
        switch (field) {
            .pins => {
                try mark(&seen, 0);
                try parsePins(&reader, out);
            },
            .unknown => {},
        }
    }
    reader.end() catch return error.AnswerSyntax;
    if (seen != 1) return error.FieldInvalid;
    assert(out.pins_count <= pins_max);
    assert(out.contents_count <= layout_contents_max);
}

fn parsePins(reader: *json.Reader, out: *Layout) ParseError!void {
    assert(out.pins_count == 0);
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u32 = 0;
    while (count <= pins_max) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == pins_max) return error.PinsTooMany;
        out.pins[count] = try parsePin(reader, out);
        for (out.pins[0..count]) |*earlier| {
            if (earlier.pin_id == out.pins[count].pin_id) return error.Repeated;
        }
        out.pins_count = count + 1;
    } else unreachable;
    assert(out.pins_count == count);
    assert(count <= pins_max);
}

const PinField = enum { pin_id, type_id, schematic_id, factory_details, last_cycle_start, expiry_time, extractor_details, contents, unknown };

fn parsePin(reader: *json.Reader, out: *Layout) ParseError!Pin {
    reader.objectBegin() catch return error.AnswerSyntax;
    var pin: Pin = .{ .pin_id = 0, .type_id = 0, .contents_at = @intCast(out.contents_count) };
    var seen: u16 = 0;
    var members: u32 = 0;
    while (try nextMember(PinField, reader, members)) |field| : (members += 1) {
        switch (field) {
            .pin_id => {
                try mark(&seen, 0);
                pin.pin_id = @intCast(try readInt(reader, 1, route.item_id_max, error.IdInvalid));
            },
            .type_id => {
                try mark(&seen, 1);
                pin.type_id = try readId(reader);
            },
            // A factory's schematic comes as either: one given twice must agree.
            .schematic_id, .factory_details => {
                try mark(&seen, if (field == .schematic_id) 2 else 3);
                const schematic = if (field == .schematic_id) try readId(reader) else try parseFactory(reader);
                if (pin.schematic_id != 0 and pin.schematic_id != schematic) return error.FieldInvalid;
                pin.schematic_id = schematic;
            },
            .last_cycle_start => {
                try mark(&seen, 4);
                pin.last_cycle_start = try readDate(reader);
            },
            .expiry_time => {
                try mark(&seen, 5);
                pin.expiry = try readDate(reader);
            },
            .extractor_details => {
                try mark(&seen, 6);
                try parseExtractor(reader, &pin);
            },
            .contents => {
                try mark(&seen, 7);
                try parseContents(reader, out, &pin);
            },
            .unknown => {},
        }
    }
    if (seen & 0b11 != 0b11) return error.FieldInvalid;
    assert(pin.pin_id >= 1 and pin.type_id >= 1);
    assert(@as(u32, pin.contents_at) + pin.contents_count == out.contents_count);
    return pin;
}

fn parseFactory(reader: *json.Reader) ParseError!u32 {
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { schematic_id, unknown };
    var schematic: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, reader, members)) |field| : (members += 1) {
        switch (field) {
            .schematic_id => {
                if (schematic != 0) return error.FieldInvalid;
                schematic = try readId(reader);
            },
            .unknown => {},
        }
    }
    if (schematic == 0) return error.FieldInvalid;
    assert(members >= 1 and members <= members_max);
    assert(schematic <= route.id_max);
    return schematic;
}

/// An extractor's details: all three of its numbers or none of them, heads skipped.
fn parseExtractor(reader: *json.Reader, pin: *Pin) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { product_type_id, cycle_time, qty_per_cycle, unknown };
    var seen: u16 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, reader, members)) |field| : (members += 1) {
        switch (field) {
            .product_type_id => {
                try mark(&seen, 0);
                pin.product_type_id = try readId(reader);
            },
            .cycle_time => {
                try mark(&seen, 1);
                pin.cycle_s = @intCast(try readInt(reader, 1, cycle_max_s, error.NumberInvalid));
            },
            .qty_per_cycle => {
                try mark(&seen, 2);
                pin.qty_per_cycle = @intCast(try readInt(reader, 0, qty_max, error.NumberInvalid));
            },
            .unknown => {},
        }
    }
    // An extractor not yet set up has no product: it is kept as no extractor.
    if (seen != 0 and seen != 0b111) return error.FieldInvalid;
    assert(pin.cycle_s <= cycle_max_s);
    assert((pin.product_type_id == 0) == (seen == 0));
}

fn parseContents(reader: *json.Reader, out: *Layout, pin: *Pin) ParseError!void {
    assert(pin.contents_count == 0);
    assert(pin.contents_at == out.contents_count);
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u32 = 0;
    while (count <= contents_max) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == contents_max or out.contents_count == layout_contents_max) return error.ContentsTooMany;
        const content = try parseContent(reader);
        const kept = out.contents[pin.contents_at..][0..count];
        for (kept) |*earlier| {
            if (earlier.type_id == content.type_id) return error.Repeated;
        }
        out.contents[pin.contents_at + count] = content;
        out.contents_count += 1;
        pin.contents_count += 1;
    } else unreachable;
    assert(pin.contents_count == count);
}

fn parseContent(reader: *json.Reader) ParseError!Content {
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { type_id, amount, unknown };
    var content: Content = .{ .type_id = 0, .amount = 0 };
    var seen: u16 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, reader, members)) |field| : (members += 1) {
        switch (field) {
            .type_id => {
                try mark(&seen, 0);
                content.type_id = try readId(reader);
            },
            .amount => {
                try mark(&seen, 1);
                content.amount = @intCast(try readInt(reader, 0, amount_max, error.NumberInvalid));
            },
            .unknown => {},
        }
    }
    if (seen != 0b11) return error.FieldInvalid;
    assert(content.type_id >= 1);
    assert(content.amount <= amount_max);
    return content;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "planets: the list keeps each colony's planet, type, system, level and last update" {
    var out: [colonies_max]Colony = undefined;
    const body =
        \\[{"last_update":"2026-12-24T10:00:00Z","num_pins":12,"owner_id":90000001,"planet_id":40000002,
        \\"planet_type":"plasma","solar_system_id":30000142,"upgrade_level":4},
        \\{"last_update":"2026-12-20T00:00:01Z","num_pins":1,"owner_id":90000001,"planet_id":40000003,
        \\"planet_type":"temperate","solar_system_id":30000142,"upgrade_level":0}]
    ;
    try testing.expectEqual(@as(u8, 2), try parseColonies(body, &out));
    try testing.expectEqual(@as(u32, 40000002), out[0].planet_id);
    try testing.expectEqual(PlanetType.plasma, out[0].planet_type);
    try testing.expectEqual(@as(u32, 30000142), out[0].system_id);
    try testing.expectEqual(@as(u8, 4), out[0].level);
    try testing.expectEqual(@as(i64, 1798106400), out[0].last_update);
    try testing.expectEqual(PlanetType.temperate, out[1].planet_type);
    try testing.expectEqual(@as(u8, 0), try parseColonies("[]", &out));
}

test "planets: a bad list is refused by name" {
    var out: [colonies_max]Colony = undefined;
    const one = "{\"last_update\":\"2026-12-24T10:00:00Z\",\"planet_id\":40000002,\"planet_type\":\"gas\",\"solar_system_id\":30000142,\"upgrade_level\":1}";
    try testing.expectError(error.PlanetTypeInvalid, parseColonies("[{\"last_update\":\"2026-12-24T10:00:00Z\",\"planet_id\":1,\"planet_type\":\"shattered\",\"solar_system_id\":1,\"upgrade_level\":1}]", &out));
    try testing.expectError(error.NumberInvalid, parseColonies("[{\"last_update\":\"2026-12-24T10:00:00Z\",\"planet_id\":1,\"planet_type\":\"gas\",\"solar_system_id\":1,\"upgrade_level\":6}]", &out));
    try testing.expectError(error.FieldInvalid, parseColonies("[{\"planet_id\":1,\"planet_type\":\"gas\",\"solar_system_id\":1,\"upgrade_level\":1}]", &out));
    try testing.expectError(error.DateInvalid, parseColonies("[{\"last_update\":\"yesterday\",\"planet_id\":1,\"planet_type\":\"gas\",\"solar_system_id\":1,\"upgrade_level\":1}]", &out));
    try testing.expectError(error.IdInvalid, parseColonies("[{\"last_update\":\"2026-12-24T10:00:00Z\",\"planet_id\":0,\"planet_type\":\"gas\",\"solar_system_id\":1,\"upgrade_level\":1}]", &out));
    try testing.expectError(error.Repeated, parseColonies("[" ++ one ++ "," ++ one ++ "]", &out));
    try testing.expectError(error.AnswerSyntax, parseColonies("{}", &out));
    // Eight colonies are kept; a ninth is refused, never cut.
    var text: [2048]u8 = undefined;
    var at: usize = 0;
    for (0..colonies_max + 1) |index| {
        const piece = try std.fmt.bufPrint(text[at..], "{s}{{\"last_update\":\"2026-12-24T10:00:00Z\",\"planet_id\":{d},\"planet_type\":\"ice\",\"solar_system_id\":3,\"upgrade_level\":2}}", .{ if (index == 0) "[" else ",", 40000000 + index });
        at += piece.len;
        text[at] = ']';
        const parsed = parseColonies(text[0 .. at + 1], &out);
        if (index < colonies_max) {
            try testing.expectEqual(@as(u8, @intCast(index + 1)), try parsed);
        } else try testing.expectError(error.ColoniesTooMany, parsed);
    }
}

test "planets: a layout keeps pins, contents, an extractor and a factory, and skips the rest" {
    const static = struct {
        var layout: Layout = .{};
    };
    const body =
        \\{"links":[{"destination_pin_id":2,"link_level":0,"source_pin_id":1}],
        \\"pins":[{"pin_id":1,"type_id":2848,"latitude":1.5,"longitude":-0.2,"contents":[{"type_id":2268,"amount":3000},{"type_id":2073,"amount":0}]},
        \\{"pin_id":1023456789012,"type_id":3060,"latitude":1,"longitude":2,"expiry_time":"2026-12-26T08:00:00Z","install_time":"2026-12-25T08:00:00Z",
        \\"last_cycle_start":"2026-12-25T20:00:00Z","extractor_details":{"cycle_time":1800,"head_radius":0.01,"heads":[{"head_id":0,"latitude":1,"longitude":2}],
        \\"product_type_id":2268,"qty_per_cycle":7012}},
        \\{"pin_id":3,"type_id":2473,"latitude":0,"longitude":0,"schematic_id":121,"factory_details":{"schematic_id":121}},
        \\{"pin_id":4,"type_id":2470,"latitude":0,"longitude":0,"factory_details":{"schematic_id":65},"last_cycle_start":"2026-12-25T23:00:00Z","contents":[]}],
        \\"routes":[{"content_type_id":2268,"destination_pin_id":2,"quantity":3000.0,"route_id":9,"source_pin_id":1,"waypoints":[3,4]}]}
    ;
    try parseLayout(body, &static.layout);
    const layout = &static.layout;
    try testing.expectEqual(@as(u32, 4), layout.pins_count);
    try testing.expectEqual(@as(u32, 2), layout.contents_count);
    const storage = &layout.pins[0];
    try testing.expectEqual(@as(u32, 2848), storage.type_id);
    try testing.expectEqual(@as(u64, 3000), layout.contentsOf(storage)[0].amount);
    try testing.expectEqual(@as(u32, 2073), layout.contentsOf(storage)[1].type_id);
    try testing.expect(storage.expiry == null and storage.product_type_id == 0 and storage.schematic_id == 0);
    const extractor = &layout.pins[1];
    try testing.expectEqual(@as(u64, 1023456789012), extractor.pin_id);
    try testing.expectEqual(@as(u32, 2268), extractor.product_type_id);
    try testing.expectEqual(@as(u32, 1800), extractor.cycle_s);
    try testing.expectEqual(@as(u32, 7012), extractor.qty_per_cycle);
    try testing.expectEqual(@as(?i64, 1798272000), extractor.expiry);
    try testing.expectEqual(@as(usize, 0), layout.contentsOf(extractor).len);
    try testing.expectEqual(@as(u32, 121), layout.pins[2].schematic_id);
    try testing.expect(layout.pins[2].last_cycle_start == null);
    try testing.expectEqual(@as(u32, 65), layout.pins[3].schematic_id);
    try testing.expectEqual(@as(?i64, 1798239600), layout.pins[3].last_cycle_start);
}

test "planets: a bad layout is refused by name" {
    const static = struct {
        var layout: Layout = .{};
    };
    const out = &static.layout;
    try testing.expectError(error.FieldInvalid, parseLayout("{\"links\":[],\"routes\":[]}", out));
    try testing.expectError(error.FieldInvalid, parseLayout("{\"pins\":[{\"pin_id\":1}]}", out));
    try testing.expectError(error.FieldInvalid, parseLayout("{\"pins\":[{\"pin_id\":1,\"type_id\":2,\"schematic_id\":3,\"factory_details\":{\"schematic_id\":4}}]}", out));
    try testing.expectError(error.FieldInvalid, parseLayout("{\"pins\":[{\"pin_id\":1,\"type_id\":2,\"extractor_details\":{\"cycle_time\":60}}]}", out));
    try testing.expectError(error.NumberInvalid, parseLayout("{\"pins\":[{\"pin_id\":1,\"type_id\":2,\"contents\":[{\"type_id\":3,\"amount\":-1}]}]}", out));
    try testing.expectError(error.NumberInvalid, parseLayout("{\"pins\":[{\"pin_id\":1,\"type_id\":2,\"extractor_details\":{\"cycle_time\":0,\"product_type_id\":5,\"qty_per_cycle\":1}}]}", out));
    try testing.expectError(error.Repeated, parseLayout("{\"pins\":[{\"pin_id\":1,\"type_id\":2},{\"pin_id\":1,\"type_id\":2}]}", out));
    try testing.expectError(error.Repeated, parseLayout("{\"pins\":[{\"pin_id\":1,\"type_id\":2,\"contents\":[{\"type_id\":3,\"amount\":1},{\"type_id\":3,\"amount\":2}]}]}", out));
    try testing.expectError(error.DateInvalid, parseLayout("{\"pins\":[{\"pin_id\":1,\"type_id\":2,\"expiry_time\":\"soon\"}]}", out));
    try testing.expectError(error.AnswerSyntax, parseLayout("[]", out));
}

test "planets: a pin holds 64 kinds of contents and a colony 128 pins; one more is refused" {
    const static = struct {
        var layout: Layout = .{};
        var text: [16 * 1024]u8 = undefined;
    };
    var at: usize = 0;
    at += (try std.fmt.bufPrint(static.text[at..], "{{\"pins\":[{{\"pin_id\":1,\"type_id\":2,\"contents\":[", .{})).len;
    for (0..contents_max + 1) |index| {
        at += (try std.fmt.bufPrint(static.text[at..], "{s}{{\"type_id\":{d},\"amount\":1}}", .{ if (index == 0) "" else ",", index + 1 })).len;
        const tail = "]}]}";
        @memcpy(static.text[at..][0..tail.len], tail);
        const parsed = parseLayout(static.text[0 .. at + tail.len], &static.layout);
        if (index < contents_max) try parsed else try testing.expectError(error.ContentsTooMany, parsed);
    }
    try testing.expectEqual(@as(u32, contents_max), static.layout.contents_count);
    at = 0;
    at += (try std.fmt.bufPrint(static.text[at..], "{{\"pins\":[", .{})).len;
    for (0..pins_max + 1) |index| {
        at += (try std.fmt.bufPrint(static.text[at..], "{s}{{\"pin_id\":{d},\"type_id\":2}}", .{ if (index == 0) "" else ",", index + 1 })).len;
        const tail = "]}";
        @memcpy(static.text[at..][0..tail.len], tail);
        const parsed = parseLayout(static.text[0 .. at + tail.len], &static.layout);
        if (index < pins_max) try parsed else try testing.expectError(error.PinsTooMany, parsed);
    }
}

test "planets: a colony holds 1,024 kinds of contents over its pins; one more is refused" {
    const static = struct {
        var layout: Layout = .{};
        var text: [64 * 1024]u8 = undefined;
    };
    const per_pin = 32;
    const pins_used = layout_contents_max / per_pin;
    var at: usize = 0;
    at += (try std.fmt.bufPrint(static.text[at..], "{{\"pins\":[", .{})).len;
    for (0..pins_used + 1) |pin| {
        at += (try std.fmt.bufPrint(static.text[at..], "{s}{{\"pin_id\":{d},\"type_id\":2,\"contents\":[", .{ if (pin == 0) "" else ",", pin + 1 })).len;
        // The pin past the bound holds one content: the 1,025th.
        const count: usize = if (pin == pins_used) 1 else per_pin;
        for (0..count) |index| {
            at += (try std.fmt.bufPrint(static.text[at..], "{s}{{\"type_id\":{d},\"amount\":1}}", .{ if (index == 0) "" else ",", index + 1 })).len;
        }
        at += (try std.fmt.bufPrint(static.text[at..], "]}}", .{})).len;
        const tail = "]}";
        @memcpy(static.text[at..][0..tail.len], tail);
        const parsed = parseLayout(static.text[0 .. at + tail.len], &static.layout);
        if (pin < pins_used) try parsed else try testing.expectError(error.ContentsTooMany, parsed);
        if (pin + 1 == pins_used) try testing.expectEqual(layout_contents_max, static.layout.contents_count);
    }
}
