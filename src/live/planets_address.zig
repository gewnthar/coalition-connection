//! The planet planners' address (roadmap core 76): everything the pilot chose is in it, so
//! a plan can be bookmarked or sent to someone. Nothing on the page is about a person.
//!
//!   /planets/plan takes these fields, under the Build page's bounds (build_address.zig):
//!   q (a search of things made on planets by name), p (the thing whose chain is shown), n
//!   (how many a day, 1 to 1,000,000) and have (a kind of planet the pilot has: barren,
//!   gas, ice, lava, oceanic, plasma, storm or temperate; once a kind). A field missing,
//!   malformed or out of range is its default, and an unknown kind is left out; a search
//!   too long, not UTF-8 or badly escaped is refused, which leaves none.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const by_hand = @import("../industry/by_hand.zig");
const book = @import("../industry/book.zig");
const planets = @import("../industry/planets.zig");
const build_address = @import("build_address.zig");

pub const path = "/planets/plan";
const PlanetType = by_hand.PlanetType;

/// The longest query `write` makes: a thing, a day's amount and every kind.
pub const address_size_max: u32 = 192;

/// Every planet type's "&have=" pair.
const have_size_max: u32 = sum: {
    var total: u32 = 0;
    for (std.enums.values(PlanetType)) |planet| total += "&have=".len + @tagName(planet).len;
    break :sum total;
};

comptime {
    assert(address_size_max >= "p=2147483647&n=1000000".len + 8 * "&have=temperate".len);
}

pub const Ask = struct {
    /// The thing whose chain is shown; 0 for none.
    product: u32 = 0,
    search: [book.search_size_max]u8 = undefined,
    search_len: u8 = 0,
    /// A search was given but broke its limits.
    search_refused: bool = false,
    daily: u32 = 1,
    /// The kinds of planet ticked, as bits of `PlanetType`.
    planets: u8 = 0,

    pub fn searchSlice(ask: *const Ask) []const u8 {
        assert(ask.search_len <= book.search_size_max);
        assert(!ask.search_refused or ask.search_len == 0);
        return ask.search[0..ask.search_len];
    }
};

/// Whether `target` is the page's.
pub fn matches(target: []const u8) bool {
    assert(target.len <= constants.http_request_size_max);
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    return std.mem.eql(u8, target[0..end], path);
}

/// Parses the target's address into `ask`; the target must be the page's.
pub fn parse(target: []const u8, ask: *Ask) void {
    assert(target.len <= constants.http_request_size_max);
    assert(matches(target));
    ask.* = .{};
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    const query = if (end < target.len) target[end + 1 ..] else "";
    var fields = std.mem.splitScalar(u8, query, '&');
    var count: u32 = 0;
    while (fields.next()) |field| : (count += 1) {
        assert(count <= query.len);
        const equals = std.mem.findScalar(u8, field, '=') orelse continue;
        parseField(ask, field[0..equals], field[equals + 1 ..]);
    }
    assert(ask.daily >= 1 and ask.daily <= planets.daily_max);
    assert(ask.product <= book.id_max);
}

fn parseField(ask: *Ask, name: []const u8, value: []const u8) void {
    assert(name.len <= constants.http_request_size_max);
    assert(value.len <= constants.http_request_size_max);
    if (std.mem.eql(u8, name, "q")) {
        ask.search_refused = !build_address.decodeText(value, &ask.search, &ask.search_len);
    } else if (std.mem.eql(u8, name, "p")) {
        ask.product = build_address.numberOf(value, book.id_max) orelse 0;
    } else if (std.mem.eql(u8, name, "n")) {
        ask.daily = @max(build_address.numberOf(value, planets.daily_max) orelse 1, 1);
    } else if (std.mem.eql(u8, name, "have")) {
        const planet = std.meta.stringToEnum(PlanetType, value) orelse return;
        ask.planets |= planets.bitOf(planet);
    }
}

/// The query of the page for `product` (0 for none) and the kinds of `planets`, with the
/// ask's day's amount; no search. The address is `path`, "?" and the query.
pub fn write(buffer: *[address_size_max]u8, ask: *const Ask, product: u32, kinds: u8) []const u8 {
    assert(product <= book.id_max);
    assert(ask.daily >= 1 and ask.daily <= planets.daily_max);
    comptime assert(fits.longest("p={d}&n={d}", struct { u32, u32 }) + have_size_max <= address_size_max);
    var w: std.Io.Writer = .fixed(buffer);
    if (product != 0) w.print("p={d}&", .{product}) catch unreachable;
    w.print("n={d}", .{ask.daily}) catch unreachable;
    for (std.enums.values(PlanetType)) |planet| {
        if (kinds & planets.bitOf(planet) != 0) w.print("&have={t}", .{planet}) catch unreachable;
    }
    assert(w.end <= address_size_max);
    return w.buffered();
}

const testing = std.testing;

test "planets address: the path names the page" {
    try testing.expect(matches("/planets/plan"));
    try testing.expect(matches("/planets/plan?p=9848&n=72"));
    try testing.expect(!matches("/planets/plan/"));
    try testing.expect(!matches("/planets"));
    try testing.expect(!matches("/planets/planx"));
}

test "planets address: the fields read back, and what is out of range is its default" {
    var ask: Ask = .{};
    parse("/planets/plan?q=Robot&p=9848&n=72&have=plasma&have=barren&have=plasma&have=moon", &ask);
    try testing.expectEqualStrings("Robot", ask.searchSlice());
    try testing.expectEqual(@as(u32, 9848), ask.product);
    try testing.expectEqual(@as(u32, 72), ask.daily);
    try testing.expectEqual(planets.bitOf(.plasma) | planets.bitOf(.barren), ask.planets);
    parse("/planets/plan?n=1000001&p=2147483648", &ask);
    try testing.expectEqual(@as(u32, 1), ask.daily);
    try testing.expectEqual(@as(u32, 0), ask.product);
    try testing.expectEqual(@as(u8, 0), ask.planets);
    parse("/planets/plan?n=1000000&n=0", &ask);
    try testing.expectEqual(@as(u32, 1), ask.daily);
    parse("/planets/plan?n=1000000", &ask);
    try testing.expectEqual(planets.daily_max, ask.daily);
    parse("/planets/plan?q=%FF%FE", &ask);
    try testing.expect(ask.search_refused);
    try testing.expectEqualStrings("", ask.searchSlice());
}

test "planets address: what it writes parses back to the same choices" {
    var ask: Ask = .{};
    parse("/planets/plan?n=1000000&have=temperate&have=gas", &ask);
    var buffer: [address_size_max]u8 = undefined;
    const written = write(&buffer, &ask, 2147483647, planets.planets_all);
    try testing.expectEqualStrings("p=2147483647&n=1000000&have=barren&have=gas&have=ice&have=lava&have=oceanic&have=plasma&have=storm&have=temperate", written);
    var back: Ask = .{};
    var address: [address_size_max + path.len + 1]u8 = undefined;
    parse(std.fmt.bufPrint(&address, "{s}?{s}", .{ path, write(&buffer, &ask, 2147483647, planets.planets_all) }) catch unreachable, &back);
    try testing.expectEqual(@as(u32, 2147483647), back.product);
    try testing.expectEqual(planets.planets_all, back.planets);
    try testing.expectEqualStrings("n=1000000&have=gas&have=temperate", write(&buffer, &ask, 0, ask.planets));
}
