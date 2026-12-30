//! Fuzz target for the inventory page's query (`cc.live.inventory_page.parseQuery`).
//!
//! Each iteration builds a query from fields in any order: a search `q` from pieces
//! (letters, spaces as "+" and "%20", tabs, a two-byte letter escaped, a lone UTF-8 lead
//! byte, broken escapes), sometimes past 100 bytes or 5 words; a filter and a sort, known
//! or not; a character and a first row near zero, their limits and past them, or not
//! digits; others ignored; any field sometimes named twice. The parser is checked against a
//! model that knows the rules from the doc comments: the search decodes ("+" a space,
//! "%XY" a byte) and is refused, leaving no search, when an escape is broken, it is past
//! 100 bytes, it isn't UTF-8 or it has more than 5 words; words are what lies between
//! ASCII whitespace; anything else unknown or malformed is the default, and the last of a
//! field named twice counts.
//!
//! The run fails with `error.LimitMissed` unless it reached a search at its longest, one
//! of 5 words, and each refusal. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const page = cc.live.inventory_page;
const inv = cc.users.inventory;

pub const Error = error{ Mismatch, LimitMissed };

const search_max: u32 = inv.search_size_max;
const query_max: u32 = 2048;
const pieces = [_][]const u8{ "a", "Z", "7", "+", "%20", "%09", "%C3%A9", "%C3", "%zz", "%2", "%", "%26", "%2B" };

const Outcome = enum(u8) { accepted, escape, too_long, not_utf8, too_many_words };

const Counts = struct {
    iterations: u32 = 0,
    outcomes: [5]u32 = @splat(0),
    longest: u32 = 0,
    five_words: u32 = 0,
};

/// What the model expects of one query.
const Model = struct {
    search: [query_max]u8 = undefined,
    search_len: u32 = 0,
    outcome: Outcome = .accepted,
    filter: inv.Filter = .all,
    sort: inv.Sort = .item,
    character: u32 = 0,
    start: u32 = 0,
};

/// Appends to a query being built; a query past `query_max` is never built.
const Builder = struct {
    bytes: [query_max]u8 = undefined,
    len: u32 = 0,

    fn add(self: *Builder, text: []const u8) void {
        assert(self.len + text.len <= query_max);
        assert(text.len < query_max);
        @memcpy(self.bytes[self.len..][0..text.len], text);
        self.len += @intCast(text.len);
    }

    fn slice(self: *const Builder) []const u8 {
        assert(self.len <= query_max);
        assert(self.bytes.len == query_max);
        return self.bytes[0..self.len];
    }
};

/// A search from pieces; the model decodes it whole, as a browser's form would be.
fn searchValue(random: std.Random, out: *Builder, model: *Model) void {
    assert(out.len + 8 * (search_max + 8) < query_max);
    const target = random.uintAtMost(u32, search_max + 4);
    const plain = random.uintLessThan(u32, 6) == 0;
    // A plain search's words: 25 letters reach 100 bytes in 4 words or 5; 16 pass 5 words
    // well before, so a search refused for its words alone comes often.
    const gap: u32 = if (random.boolean()) 25 else 16;
    const begin = out.len;
    var made: u32 = 0;
    while (made < target) : (made += 1) {
        const piece = if (plain) (if (made % gap == gap - 1) "+" else "b") else pieces[random.uintLessThan(usize, pieces.len)];
        out.add(piece);
    }
    const broken = decodeInto(out.bytes[begin..out.len], model);
    model.outcome = judge(model.search[0..model.search_len], broken);
    assert(model.search_len <= out.len - begin);
}

/// Decodes `encoded` into the model's search; true when an escape is broken.
fn decodeInto(encoded: []const u8, model: *Model) bool {
    assert(encoded.len < query_max);
    model.search_len = 0;
    var at: usize = 0;
    while (at < encoded.len) {
        assert(model.search_len <= at);
        if (encoded[at] == '%') {
            if (encoded.len - at < 3) return true;
            const high = std.fmt.charToDigit(encoded[at + 1], 16) catch return true;
            const low = std.fmt.charToDigit(encoded[at + 2], 16) catch return true;
            model.search[model.search_len] = high * 16 + low;
            at += 3;
        } else {
            model.search[model.search_len] = if (encoded[at] == '+') ' ' else encoded[at];
            at += 1;
        }
        model.search_len += 1;
    }
    return false;
}

fn judge(search: []const u8, escape_broken: bool) Outcome {
    assert(search.len <= query_max);
    if (escape_broken) return .escape;
    if (search.len > search_max) return .too_long;
    if (!std.unicode.utf8ValidateSlice(search) or std.mem.findScalar(u8, search, 0) != null) return .not_utf8;
    if (wordsOf(search) > inv.words_max) return .too_many_words;
    return .accepted;
}

fn wordsOf(search: []const u8) u32 {
    var words = std.mem.tokenizeAny(u8, search, " \t\n\r\x0b\x0c");
    var count: u32 = 0;
    while (words.next()) |_| : (count += 1) assert(count <= search.len);
    return count;
}

/// A number field: near zero, at `max`, past it, or not digits; the model's value.
fn numberValue(random: std.Random, out: *Builder, max: u32) u32 {
    assert(max > 0);
    var digits: [24]u8 = undefined;
    const choice = random.uintLessThan(u32, 6);
    const text, const value: u32 = switch (choice) {
        0 => .{ "0", 0 },
        1 => .{ std.fmt.bufPrint(&digits, "{d}", .{max}) catch unreachable, max },
        2 => .{ std.fmt.bufPrint(&digits, "{d}", .{@as(u64, max) + 1}) catch unreachable, 0 },
        3 => .{ "-5", 0 },
        4 => .{ "", 0 },
        else => blk: {
            const n = random.uintAtMost(u32, max);
            break :blk .{ std.fmt.bufPrint(&digits, "{d}", .{n}) catch unreachable, n };
        },
    };
    out.add(text);
    assert(value <= max);
    return value;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    var out: Builder = .{};
    var model: Model = .{};
    const fields = random.uintAtMost(u32, 7);
    for (0..fields) |index| {
        if (index > 0) out.add("&");
        switch (random.uintLessThan(u32, 6)) {
            0 => {
                out.add("q=");
                searchValue(random, &out, &model);
            },
            1 => {
                const known = random.boolean();
                const filter: inv.Filter = @fromBackingInt(@intCast(random.uintLessThan(u8, 4)));
                out.add("filter=");
                out.add(if (known) @tagName(filter) else "nope");
                model.filter = if (known) filter else .all;
            },
            2 => {
                const known = random.boolean();
                const sort: inv.Sort = @fromBackingInt(@intCast(random.uintLessThan(u8, 3)));
                out.add("sort=");
                out.add(if (known) @tagName(sort) else "Item");
                model.sort = if (known) sort else .item;
            },
            3 => {
                out.add("character=");
                model.character = numberValue(random, &out, inv.id_max);
            },
            4 => {
                out.add("start=");
                model.start = numberValue(random, &out, page.start_max);
            },
            else => out.add("other=1"),
        }
    }
    try check(&out, &model, counts);
}

fn check(out: *const Builder, model: *const Model, counts: *Counts) Error!void {
    assert(model.search_len <= query_max);
    var ask: inv.Ask = undefined;
    const refused = page.parseQuery(out.slice(), &ask);
    if (refused != (model.outcome != .accepted)) return error.Mismatch;
    if (ask.filter != model.filter or ask.sort != model.sort) return error.Mismatch;
    if (ask.character != model.character or ask.start != model.start) return error.Mismatch;
    const search = model.search[0..model.search_len];
    if (model.outcome == .accepted) {
        if (!std.mem.eql(u8, ask.searchSlice(), search)) return error.Mismatch;
        var words = std.mem.tokenizeAny(u8, search, " \t\n\r\x0b\x0c");
        for (0..inv.words_max) |index| {
            const want = words.next() orelse "";
            if (!std.mem.eql(u8, ask.word(index), want)) return error.Mismatch;
        }
        if (search.len == search_max) counts.longest += 1;
        if (ask.word_count == inv.words_max) counts.five_words += 1;
    } else if (ask.search_len != 0 or ask.word_count != 0) return error.Mismatch;
    counts.outcomes[@backingInt(model.outcome)] += 1;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x1a7e_0e17_1a7e_0e17);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz inventory_query: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz inventory_query: seed={d} outcomes={any} longest={d} five words={d}\n", .{ seed, counts.outcomes, counts.longest, counts.five_words });
    for (counts.outcomes) |count| if (count == 0) return error.LimitMissed;
    if (counts.longest == 0 or counts.five_words == 0) return error.LimitMissed;
}
