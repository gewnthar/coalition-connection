//! Fuzz target for a group's name and a description or request note
//! (`cc.access.groups.parseName` and `parseText`).
//!
//! Each iteration builds text from pieces (letters, spaces, two- and four-byte characters,
//! the characters a label refuses, a broken byte) at a length near or past the limit,
//! sometimes padded with spaces, and checks both parsers against a model that knows the
//! rules from the doc comments: valid UTF-8 first, then at most the limit in bytes once
//! the outer spaces are trimmed, then no refused character, and for a name not empty. The
//! model keeps its own list of refused code points and its own trim.
//!
//! The run fails with `error.LimitMissed` unless it reached a name and a text at their
//! longest, an empty text, and each refusal of each parser. Every loop is bounded; a
//! failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const groups = cc.access.groups;

pub const Error = error{ Mismatch, LimitMissed };

const name_max: u32 = groups.name_size_max;
const text_max: u32 = groups.text_size_max;
/// Room for a text past the limit, with padding on both sides.
const buffer_max: u32 = text_max + 32;

const pieces = [_][]const u8{ "a", "Z", "7", " ", "\u{e9}", "\u{1F680}", "\n", "\x7f", "\u{85}", "\u{202E}", "\u{2028}", "\u{2067}", "\u{200F}", "\xff" };

/// What a parser answers, as the model names it.
const Outcome = enum(u8) { accepted, empty, not_utf8, too_long, refused };

const Counts = struct {
    iterations: u32 = 0,
    /// Per parser (name, text), per outcome.
    outcomes: [2][5]u32 = @splat(@splat(0)),
    longest_name: u32 = 0,
    longest_text: u32 = 0,
};

/// Whether the model refuses code point `cp`: C0, DEL and C1 controls, the line and
/// paragraph separators, and the bidirectional marks, embeddings, overrides and isolates.
fn modelRefused(cp: u21) bool {
    const ranges = [_][2]u21{ .{ 0, 0x1f }, .{ 0x7f, 0x9f }, .{ 0x061c, 0x061c }, .{ 0x200e, 0x200f }, .{ 0x2028, 0x202e }, .{ 0x2066, 0x2069 } };
    for (ranges) |range| {
        if (cp >= range[0] and cp <= range[1]) return true;
    }
    return false;
}

/// The model's answer for `text` with limit `size_max`; `name` refuses empty.
fn model(text: []const u8, size_max: u32, name: bool) Outcome {
    if (!std.unicode.utf8ValidateSlice(text)) return .not_utf8;
    var start: usize = 0;
    var end: usize = text.len;
    while (start < end and text[start] == ' ') start += 1;
    while (end > start and text[end - 1] == ' ') end -= 1;
    if (end - start > size_max) return .too_long;
    var view = std.unicode.Utf8View.initUnchecked(text[start..end]).iterator();
    var count: u32 = 0;
    while (view.nextCodepoint()) |cp| : (count += 1) {
        assert(count < text.len);
        if (modelRefused(cp)) return .refused;
    }
    if (end == start) return if (name) .empty else .accepted;
    return .accepted;
}

/// Text in `buffer`: pieces up to a drawn length near `size_max`, padded now and then.
fn draw(random: std.Random, buffer: *[buffer_max]u8, size_max: u32) []const u8 {
    assert(size_max + 16 <= buffer_max);
    const target: u32 = switch (random.uintLessThan(u8, 4)) {
        0 => random.uintAtMost(u32, 4),
        1 => size_max - random.uintAtMost(u32, 3),
        2 => size_max + random.uintAtMost(u32, 3),
        else => random.uintAtMost(u32, size_max + 4),
    };
    // Only clean pieces, so a text at its longest comes up; mostly clean; or any piece.
    const mode = random.uintLessThan(u8, 3);
    var len: u32 = 0;
    var placed: u32 = 0;
    while (len < target and placed < buffer_max) : (placed += 1) {
        const clean = mode == 0 or (mode == 1 and random.uintLessThan(u8, 16) != 0);
        const piece = if (clean) pieces[random.uintLessThan(u32, 5)] else pieces[random.uintLessThan(u32, pieces.len)];
        if (len + piece.len > buffer_max - 8) break;
        @memcpy(buffer[len..][0..piece.len], piece);
        len += @intCast(piece.len);
    }
    if (random.uintLessThan(u8, 4) == 0) {
        const pad = random.uintAtMost(u32, 3);
        @memset(buffer[len..][0..pad], ' ');
        len += pad;
    }
    assert(len <= buffer_max);
    return buffer[0..len];
}

fn outcomeOf(err: groups.TextError) Outcome {
    return switch (err) {
        error.TextNotUtf8 => .not_utf8,
        error.TextTooLong => .too_long,
        error.TextCharacterRefused => .refused,
        error.NameEmpty => .empty,
    };
}

fn step(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    var buffer: [buffer_max]u8 = undefined;
    const for_name = random.boolean();
    const size_max = if (for_name) name_max else text_max;
    const text = draw(random, &buffer, size_max);
    const wanted = model(text, size_max, for_name);
    var got: Outcome = .accepted;
    var kept: []const u8 = "";
    var name: groups.Name = undefined;
    var body: groups.Text = undefined;
    if (for_name) {
        if (groups.parseName(text)) |parsed| {
            name = parsed;
            kept = name.slice();
        } else |err| got = outcomeOf(err);
    } else {
        if (groups.parseText(text)) |parsed| {
            body = parsed;
            kept = body.slice();
            if (kept.len == 0) got = .empty;
        } else |err| got = outcomeOf(err);
    }
    // An empty text is accepted: the model says accepted, the run counts it apart.
    const counted: Outcome = if (!for_name and wanted == .accepted and got == .empty) .empty else wanted;
    if (got != counted) {
        std.debug.print("fuzz group_text: wanted {t}, got {t} for \"{s}\"\n", .{ wanted, got, text });
        return error.Mismatch;
    }
    if (got == .accepted and !std.mem.eql(u8, kept, std.mem.trim(u8, text, " "))) return error.Mismatch;
    counts.outcomes[@intFromBool(!for_name)][@backingInt(got)] += 1;
    if (got == .accepted and for_name and kept.len == name_max) counts.longest_name += 1;
    if (got == .accepted and !for_name and kept.len == text_max) counts.longest_text += 1;
}

fn reachedAll(counts: *const Counts) bool {
    const name = counts.outcomes[0];
    const text = counts.outcomes[1];
    const name_all = name[0] > 0 and name[1] > 0 and name[2] > 0 and name[3] > 0 and name[4] > 0;
    const text_all = text[0] > 0 and text[1] > 0 and text[2] > 0 and text[3] > 0 and text[4] > 0;
    return name_all and text_all and counts.longest_name > 0 and counts.longest_text > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x9e0b_7e47_9e0b_7e47);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz group_text: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz group_text: seed={d} name={any} text={any} longest name={d} longest text={d}\n", .{
        seed, counts.outcomes[0], counts.outcomes[1], counts.longest_name, counts.longest_text,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
