//! Fuzz target for the planet planners' address (`cc.live.planets_address.parse`) and the
//! page worked out from it (`cc.live.planets_page.render`).
//!
//! Each iteration builds an address from fields in any order, any of them sometimes named
//! twice: p (a thing, from good IDs, 0, past 2^31 - 1 and not digits), n (how many a day,
//! at its limits, past them and malformed), have (every kind, unknown names, empty) and q
//! (a search from pieces, sometimes badly escaped or past 64 bytes). The parser is checked
//! against a model of the rules in its doc comment: a field missing or bad is its default,
//! the last p and n count, every good kind named is ticked, and a search too long or
//! broken is refused. The query `write` makes parses back to the same choices. Every
//! sixteenth address is rendered over Robotics' chain: it is a whole page. One address in
//! eight ticks every kind.
//!
//! The run fails with `error.LimitMissed` unless it reached the most a day, a refused
//! search, a thing whose chain is shown and every kind ticked. Every loop is bounded; a
//! failing seed replays.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const address = cc.live.planets_address;
const page = cc.live.planets_page;
const planets = cc.industry.planets;
const book_type = cc.industry.book;
const by_hand = cc.industry.by_hand;

pub const Error = error{ Mismatch, LimitMissed };

const target_max: u32 = 1024;
const fields_max: u32 = 12;
const pieces = [_][]const u8{ "Ro", "bo", "t", "+", "%20", "%C3%A9", "%C3", "%zz", "%", "metals", "a" };

const Number = struct { text: []const u8, value: ?u32 };
const products = [_]Number{ .{ .text = "9848", .value = 9848 }, .{ .text = "2398", .value = 2398 }, .{ .text = "0", .value = 0 }, .{ .text = "2147483647", .value = 2147483647 }, .{ .text = "2147483648", .value = null }, .{ .text = "x", .value = null }, .{ .text = "", .value = null }, .{ .text = "2267", .value = 2267 } };
const dailies = [_]Number{ .{ .text = "1", .value = 1 }, .{ .text = "1000000", .value = 1_000_000 }, .{ .text = "1000001", .value = null }, .{ .text = "0", .value = null }, .{ .text = "-1", .value = null }, .{ .text = "72", .value = 72 }, .{ .text = "", .value = null } };
const kinds = [_][]const u8{ "barren", "gas", "ice", "lava", "oceanic", "plasma", "storm", "temperate", "moon", "", "Barren" };

const Counts = struct {
    iterations: u32 = 0,
    largest: u32 = 0,
    refused: u32 = 0,
    chains: u32 = 0,
    every: u32 = 0,
};

const world = struct {
    var book: book_type.Book = .{};
    var planner: cc.industry.planner.Planner = .{};
    var buffer: [cc.constants.login_characters_page_size_max]u8 = undefined;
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

/// Adds a search to `builder`; returns whether the parser must refuse it.
fn addSearch(random: std.Random, builder: *Builder) bool {
    assert(builder.len < target_max - 400);
    const start = builder.len;
    const count = random.intRangeAtMost(u32, 0, 40);
    var at: u32 = 0;
    while (at < count) : (at += 1) builder.add(pieces[random.uintLessThan(usize, pieces.len)]);
    return refusedByModel(builder.bytes[start..builder.len]);
}

/// The model of a search's rules: more than three bytes a byte allowed as written, an
/// escape broken, not UTF-8, or more than 64 bytes once trimmed of spaces is refused.
fn refusedByModel(encoded: []const u8) bool {
    assert(encoded.len <= target_max);
    if (encoded.len > book_type.search_size_max * 3) return true;
    var decoded: [target_max]u8 = undefined;
    var len: u32 = 0;
    var at: u32 = 0;
    while (at < encoded.len) : (len += 1) {
        assert(len < target_max);
        const byte = encoded[at];
        if (byte == '%') {
            if (at + 3 > encoded.len) return true;
            decoded[len] = std.fmt.parseUnsigned(u8, encoded[at + 1 .. at + 3], 16) catch return true;
            at += 3;
        } else {
            decoded[len] = if (byte == '+') ' ' else byte;
            at += 1;
        }
    }
    const trimmed = std.mem.trim(u8, decoded[0..len], " ");
    return !std.unicode.utf8ValidateSlice(trimmed) or trimmed.len > book_type.search_size_max;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    var builder: Builder = .{};
    builder.add(address.path);
    var model: address.Ask = .{};
    var refused = false;
    var searched = false;
    builder.add("?");
    // One address in eight ticks every kind first, which few random ones would.
    if (random.uintLessThan(u8, 8) == 0) {
        for (kinds[0..by_hand.planet_types_count]) |kind| {
            builder.add("have=");
            builder.add(kind);
            builder.add("&");
        }
        model.planets = planets.planets_all;
    }
    const fields = random.intRangeAtMost(u32, 0, fields_max);
    var at: u32 = 0;
    while (at < fields) : (at += 1) {
        if (at > 0) builder.add("&");
        switch (random.uintLessThan(u8, 4)) {
            0 => {
                const number = products[random.uintLessThan(usize, products.len)];
                builder.add("p=");
                builder.add(number.text);
                model.product = number.value orelse 0;
            },
            1 => {
                const number = dailies[random.uintLessThan(usize, dailies.len)];
                builder.add("n=");
                builder.add(number.text);
                model.daily = number.value orelse 1;
            },
            2 => {
                const kind = kinds[random.uintLessThan(usize, kinds.len)];
                builder.add("have=");
                builder.add(kind);
                if (std.meta.stringToEnum(by_hand.PlanetType, kind)) |planet| model.planets |= planets.bitOf(planet);
            },
            else => {
                if (searched) continue;
                searched = true;
                builder.add("q=");
                refused = addSearch(random, &builder);
            },
        }
    }
    var ask: address.Ask = .{};
    address.parse(builder.bytes[0..builder.len], &ask);
    try check(&ask, &model, refused);
    counts.largest += @intFromBool(ask.daily == planets.daily_max);
    counts.refused += @intFromBool(ask.search_refused);
    counts.every += @intFromBool(ask.planets == planets.planets_all);
    try checkWrite(&ask);
    if (counts.iterations % 16 != 0) return;
    const view: page.View = .{ .book = &world.book, .planner = &world.planner };
    const written = page.render(&world.buffer, &ask, &view);
    if (!std.mem.endsWith(u8, written, "</html>\n")) return error.Mismatch;
    if (std.mem.find(u8, written, "more to show than it can hold") != null) return error.Mismatch;
    counts.chains += @intFromBool(std.mem.find(u8, written, " a day</h3>") != null);
}

fn check(ask: *const address.Ask, model: *const address.Ask, refused: bool) Error!void {
    assert(model.daily >= 1);
    assert(ask.daily >= 1 and ask.daily <= planets.daily_max);
    if (ask.product != model.product or ask.daily != model.daily or ask.planets != model.planets) return error.Mismatch;
    if (ask.search_refused != refused) return error.Mismatch;
    if (ask.search_refused and ask.search_len != 0) return error.Mismatch;
    if (!std.unicode.utf8ValidateSlice(ask.searchSlice())) return error.Mismatch;
}

/// The query `write` makes parses back to the same choices, with no search.
fn checkWrite(ask: *const address.Ask) Error!void {
    assert(ask.daily >= 1);
    assert(ask.product <= book_type.id_max);
    var query: [address.address_size_max]u8 = undefined;
    var target: [address.address_size_max + address.path.len + 1]u8 = undefined;
    const written = std.fmt.bufPrint(&target, "{s}?{s}", .{ address.path, address.write(&query, ask, ask.product, ask.planets) }) catch unreachable;
    var back: address.Ask = .{};
    address.parse(written, &back);
    if (back.product != ask.product or back.daily != ask.daily or back.planets != ask.planets) return error.Mismatch;
    if (back.search_len != 0 or back.search_refused) return error.Mismatch;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x9a1a_e7e5_9a1a_e7e5);
    const random = prng.random();
    var counts: Counts = .{};
    planets.testBook(&world.book, &planets.robotics_chain) catch unreachable;
    world.planner.clear();
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz planets_address: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz planets_address: seed={d} largest={d} refused={d} chains={d} every={d}\n", .{ seed, counts.largest, counts.refused, counts.chains, counts.every });
    if (counts.largest == 0 or counts.refused == 0 or counts.chains == 0 or counts.every == 0) return error.LimitMissed;
}
