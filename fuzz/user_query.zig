//! Fuzz target for the people list's query (`cc.admin.user_reads.parseUsersQuery`) and a
//! person's page's (`parseUserQuery`).
//!
//! Each iteration builds a query from fields in any order: a `name` whose value is built
//! from pieces (letters, spaces as "+" and "%20", escapes of printable and refused bytes,
//! broken escapes, a literal "%" and "_"), sometimes past a name's length or padded with
//! spaces; an `after` or a `before` (or both) holding an ID near zero and int8's edge, with
//! a leading zero or empty; a `main` built from the same pieces as a name; an `id` near
//! zero and int8's edge; others ignored, an old `page` among them; any field sometimes named
//! twice. Both parsers are checked against a model that knows the rules from the doc
//! comments: a field named twice is refused; a name decodes ("+" a space, "%XY" a byte) into
//! at most twice a name's length, has its outer spaces trimmed, then must be at most a
//! name's length of printable ASCII; `after` and `before` are not both there, and the one
//! there is an ID; a `main` comes only with one of them and decodes to a name EVE could give
//! (one to a name's length of printable ASCII, no outer space); an ID is plain decimal above
//! zero within int8, and required for a person's page.
//!
//! The run fails with `error.LimitMissed` unless it reached a search at its longest, an
//! empty one, a page after and one before a person with a main at its longest, and each
//! refusal. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const user_reads = cc.admin.user_reads;

pub const Error = error{ Mismatch, LimitMissed };

const search_max: u32 = user_reads.search_size_max;
const main_max: u32 = cc.users.name_size_max;
const query_max: u32 = 1024;

const name_pieces = [_][]const u8{ "a", "Z", "7", "'", "-", "+", "%20", "%41", "%25", "_", "%0A", "%7F", "%C3", "%zz", "%2", "%" };

/// What the model expects of the people list's query.
const Outcome = enum(u8) { accepted, twice, escape, too_long, refused_byte, cursor_invalid };

const Counts = struct {
    iterations: u32 = 0,
    outcomes: [6]u32 = @splat(0),
    longest: u32 = 0,
    empty: u32 = 0,
    /// Accepted pages after and before a person, and the longest main a cursor held.
    sides: [2]u32 = @splat(0),
    longest_main: u32 = 0,
    ids: [2]u32 = @splat(0), // accepted, refused
};

/// Appends to a query being built; a query past `query_max` is never built.
const Builder = struct {
    bytes: [query_max]u8 = undefined,
    len: u32 = 0,

    fn add(self: *Builder, text: []const u8) void {
        assert(self.len + text.len <= query_max);
        @memcpy(self.bytes[self.len..][0..text.len], text);
        self.len += @intCast(text.len);
    }

    fn field(self: *Builder, comptime name: []const u8, value: []const u8) void {
        comptime assert(name.len > 0);
        assert(std.mem.findScalar(u8, value, '&') == null);
        if (self.len > 0) self.add("&");
        self.add(name ++ "=");
        self.add(value);
    }

    fn slice(self: *const Builder) []const u8 {
        assert(self.len <= query_max);
        return self.bytes[0..self.len];
    }
};

/// A name's encoded value, from pieces, sometimes padded with spaces.
fn nameValue(random: std.Random, out: *Builder) void {
    const target = random.uintAtMost(u32, search_max + 8);
    const pad = random.uintLessThan(u32, 4) == 0;
    // Sometimes only letters, so a search at its longest comes up.
    const plain = random.uintLessThan(u32, 8) == 0;
    if (pad) out.add("++");
    var made: u32 = 0;
    while (made < target) : (made += 1) {
        // Mostly letters, so long searches come up.
        const piece = if (!plain and random.uintLessThan(u32, 4) == 0) name_pieces[random.uintLessThan(usize, name_pieces.len)] else "b";
        out.add(piece);
    }
    if (pad) out.add("%20+");
    assert(out.len >= target);
    assert(out.len <= 4 * target + 7);
}

/// The model's search for an encoded value, or why it is refused.
fn modelSearch(encoded: []const u8, out: *[search_max]u8) union(enum) { ok: u32, refused: Outcome } {
    var decoded: [2 * search_max]u8 = undefined;
    var len: u32 = 0;
    var at: usize = 0;
    while (at < encoded.len) : (len += 1) {
        if (len == decoded.len) return .{ .refused = .too_long };
        if (encoded[at] == '%') {
            if (encoded.len - at < 3 or !std.ascii.isHex(encoded[at + 1]) or !std.ascii.isHex(encoded[at + 2])) return .{ .refused = .escape };
            decoded[len] = std.fmt.parseInt(u8, encoded[at + 1 .. at + 3], 16) catch unreachable;
            at += 3;
        } else {
            decoded[len] = if (encoded[at] == '+') ' ' else encoded[at];
            at += 1;
        }
    }
    var start: u32 = 0;
    var end: u32 = len;
    while (start < end and decoded[start] == ' ') start += 1;
    while (end > start and decoded[end - 1] == ' ') end -= 1;
    if (end - start > search_max) return .{ .refused = .too_long };
    for (decoded[start..end]) |byte| if (byte < 0x20 or byte > 0x7e) return .{ .refused = .refused_byte };
    @memcpy(out[0 .. end - start], decoded[start..end]);
    assert(end - start <= search_max);
    assert(len <= encoded.len);
    return .{ .ok = end - start };
}

/// The ID the model takes `digits` for, or null when it is refused.
fn modelId(digits: []const u8) ?u64 {
    if (digits.len == 0 or digits.len > 19 or digits[0] == '0') return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    const id = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (id == 0 or id > std.math.maxInt(i64)) return null;
    assert(std.math.log10_int(id) + 1 == digits.len);
    assert(digits.len <= 19);
    return id;
}

fn idValue(random: std.Random, out: *[24]u8) []const u8 {
    const edge: u64 = std.math.maxInt(i64);
    const text: []const u8 = switch (random.uintLessThan(u32, 6)) {
        0 => "",
        1 => "0",
        2 => "01",
        3 => std.fmt.bufPrint(out, "{d}", .{edge - 1 + random.uintAtMost(u64, 2)}) catch unreachable,
        else => std.fmt.bufPrint(out, "{d}", .{1 + random.uintAtMost(u32, 99)}) catch unreachable,
    };
    assert(text.len <= 19);
    assert(text.len == 0 or text[0] != '-');
    return text;
}

/// The model's main for an encoded value: its length, or null when it is refused.
fn modelMain(encoded: []const u8, out: *[main_max]u8) ?u32 {
    var decoded: [3 * main_max]u8 = undefined;
    var len: u32 = 0;
    var at: usize = 0;
    while (at < encoded.len) : (len += 1) {
        if (len == decoded.len) return null;
        if (encoded[at] == '%') {
            if (encoded.len - at < 3 or !std.ascii.isHex(encoded[at + 1]) or !std.ascii.isHex(encoded[at + 2])) return null;
            decoded[len] = std.fmt.parseInt(u8, encoded[at + 1 .. at + 3], 16) catch unreachable;
            at += 3;
        } else {
            decoded[len] = if (encoded[at] == '+') ' ' else encoded[at];
            at += 1;
        }
    }
    if (len == 0 or len > main_max or decoded[0] == ' ' or decoded[len - 1] == ' ') return null;
    for (decoded[0..len]) |byte| if (byte < 0x20 or byte > 0x7e) return null;
    @memcpy(out[0..len], decoded[0..len]);
    assert(len <= main_max);
    assert(len <= encoded.len);
    return len;
}

/// What the people list's query is built from, for the model.
const UsersAsk = struct {
    has_name: bool,
    sides: [2]bool,
    has_main: bool,
    twice: bool,
};

fn buildUsers(random: std.Random, query: *Builder, name: *Builder, main: *Builder, id_text: *[24]u8) UsersAsk {
    const ask: UsersAsk = .{
        .has_name = random.boolean(),
        .sides = .{ random.boolean(), random.uintLessThan(u32, 4) == 0 },
        .has_main = random.boolean(),
        .twice = random.uintLessThan(u32, 16) == 0,
    };
    if (ask.has_name) nameValue(random, name);
    if (ask.has_main) nameValue(random, main);
    const id = idValue(random, id_text);
    if (random.boolean()) query.field("other", "1");
    if (random.uintLessThan(u32, 4) == 0) query.field("page", "3");
    if (ask.sides[1]) query.field("before", id);
    if (ask.has_main) query.field("main", main.slice());
    if (ask.has_name) query.field("name", name.slice());
    if (ask.sides[0]) query.field("after", id);
    if (ask.twice) query.field("name", "a");
    assert(query.len > 0 or !(ask.has_name or ask.has_main or ask.twice));
    assert(id.len <= 19);
    return ask;
}

fn stepUsers(random: std.Random, counts: *Counts) Error!void {
    var query: Builder = .{};
    var name: Builder = .{};
    var main: Builder = .{};
    var id_text: [24]u8 = undefined;
    const ask = buildUsers(random, &query, &name, &main, &id_text);
    const id = if (ask.sides[0] or ask.sides[1]) fieldOf(query.slice(), if (ask.sides[0]) "after" else "before") else "";
    var want: Outcome = if (ask.twice and ask.has_name) .twice else .accepted;
    var search: [search_max]u8 = undefined;
    var search_len: u32 = 0;
    var main_bytes: [main_max]u8 = undefined;
    var main_len: u32 = 0;
    var id_want: u64 = 0;
    if (ask.twice and !ask.has_name) search_len = 1;
    if (ask.twice and !ask.has_name) search[0] = 'a';
    if (want == .accepted and ask.has_name) switch (modelSearch(name.slice(), &search)) {
        .ok => |len| search_len = len,
        .refused => |why| want = why,
    };
    if (want == .accepted and (ask.sides[0] and ask.sides[1])) want = .cursor_invalid;
    if (want == .accepted and (ask.sides[0] or ask.sides[1])) id_want = modelId(id) orelse 0;
    if (want == .accepted and (ask.sides[0] or ask.sides[1]) and id_want == 0) want = .cursor_invalid;
    if (want == .accepted and ask.has_main) main_len = modelMain(main.slice(), &main_bytes) orelse 0;
    if (want == .accepted and ask.has_main and (main_len == 0 or id_want == 0)) want = .cursor_invalid;
    const got = user_reads.parseUsersQuery(query.slice());
    counts.outcomes[@backingInt(want)] += 1;
    if (want != .accepted) {
        if (got) |_| return mismatch("users", query.slice()) else |_| return;
    }
    assert(want == .accepted and search_len <= search_max);
    const parsed = got catch return mismatch("users", query.slice());
    const cursor = &parsed.cursor;
    assert(main_len <= main_max);
    const main_got = cursor.main.slice() orelse "";
    if (cursor.id != id_want or cursor.before != ask.sides[1] or !std.mem.eql(u8, main_got, main_bytes[0..main_len]) or
        !std.mem.eql(u8, parsed.search.slice(), search[0..search_len])) return mismatch("users", query.slice());
    counts.longest = @max(counts.longest, search_len);
    counts.empty += @intFromBool(ask.has_name and search_len == 0);
    if (id_want > 0) counts.sides[@intFromBool(cursor.before)] += 1;
    counts.longest_main = @max(counts.longest_main, main_len);
}

/// The value of a field the builder wrote once, for the model.
fn fieldOf(query: []const u8, name: []const u8) []const u8 {
    var key: [16]u8 = undefined;
    assert(name.len < key.len);
    @memcpy(key[0..name.len], name);
    key[name.len] = '=';
    const start = (std.mem.find(u8, query, key[0 .. name.len + 1]) orelse unreachable) + name.len + 1;
    const end = std.mem.findScalarPos(u8, query, start, '&') orelse query.len;
    assert(start <= end);
    assert(end <= query.len);
    return query[start..end];
}

fn stepUser(random: std.Random, counts: *Counts) Error!void {
    var query: Builder = .{};
    var digits: [24]u8 = undefined;
    const edge: u64 = std.math.maxInt(i64);
    const id_text: []const u8 = switch (random.uintLessThan(u32, 6)) {
        0 => "",
        1 => "0",
        2 => std.fmt.bufPrint(&digits, "0{d}", .{random.uintAtMost(u32, 9)}) catch unreachable,
        3 => std.fmt.bufPrint(&digits, "{d}", .{edge - 1 + random.uintAtMost(u64, 2)}) catch unreachable,
        else => std.fmt.bufPrint(&digits, "{d}", .{1 + random.uintAtMost(u32, 99)}) catch unreachable,
    };
    const present = random.uintLessThan(u32, 8) != 0;
    const twice = present and random.uintLessThan(u32, 16) == 0;
    if (random.boolean()) query.field("page", "1");
    if (present) query.field("id", id_text);
    if (twice) query.field("id", "5");
    const plain = id_text.len > 0 and id_text[0] != '0';
    const value: u64 = if (plain) std.fmt.parseInt(u64, id_text, 10) catch 0 else 0;
    const accepted = present and !twice and value > 0 and value <= edge;
    const got = user_reads.parseUserQuery(query.slice());
    counts.ids[@intFromBool(!accepted)] += 1;
    if (!accepted) {
        if (got) |_| return mismatch("user", query.slice()) else |_| return;
    }
    assert(accepted and value > 0);
    const id = got catch return mismatch("user", query.slice());
    if (id != value) return mismatch("user", query.slice());
}

fn mismatch(comptime which: []const u8, query: []const u8) Error {
    comptime assert(which.len > 0);
    assert(query.len <= query_max);
    std.debug.print("fuzz user_query: {s} query \"{s}\" disagrees with the model\n", .{ which, query });
    return error.Mismatch;
}

fn reachedAll(counts: *const Counts) bool {
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    assert(counts.longest <= search_max);
    for (counts.outcomes) |count| if (count == 0) return false;
    return counts.longest == search_max and counts.empty > 0 and counts.sides[0] > 0 and counts.sides[1] > 0 and
        counts.longest_main == main_max and counts.ids[0] > 0 and counts.ids[1] > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x51ac_e0de_51ac_e0de);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        const result = if (random.boolean()) stepUsers(random, &counts) else stepUser(random, &counts);
        result catch |err| {
            std.debug.print("fuzz user_query: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz user_query: seed={d} outcomes={any} longest={d} empty={d} sides={any} longest main={d} ids={any}\n", .{
        seed, counts.outcomes, counts.longest, counts.empty, counts.sides, counts.longest_main, counts.ids,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
