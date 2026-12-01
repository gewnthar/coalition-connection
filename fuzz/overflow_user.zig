//! Fuzz target for the overflow user file's parser (`cc.overflow_user.parse`).
//!
//! Each iteration builds one text and checks the parser against a model that knows the
//! rule from its doc comment: the text is a user ID below the "no user" value, written in
//! decimal exactly as `{d}` writes it, followed by one newline. The model checks that by
//! printing the value back, never by reading the digits the way the parser does. Texts
//! come four ways:
//!
//!   - a user ID the generator drew, near 0, near 65534, near the largest or anywhere,
//!     written canonically with its newline; the parser must give exactly that ID;
//!   - the same, at or past the "no user" value, which must be refused;
//!   - a canonical text mutated: a byte changed, put in or taken out, or the newline
//!     doubled, dropped or turned into "\r\n";
//!   - bytes drawn from digits, newlines and a few others, up to two bytes past the
//!     longest file.
//!
//! The run fails with `error.LimitMissed` unless it reached 0, the largest ID accepted,
//! the "no user" value and past it refused, a leading zero, a missing newline, a text too
//! long, mutated texts both accepted and refused, and random texts both accepted and
//! refused. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const overflow_user = cc.overflow_user;
const uid_t = std.os.linux.uid_t;

pub const Error = error{ Mismatch, LimitMissed };

const uid_none: uid_t = std.math.maxInt(uid_t);
/// The longest file the parser takes: the largest user ID's digits and a newline.
const file_size_max: u32 = cc.constants.overflow_uid_file_size_max;
/// Texts run two bytes past the longest file, so the length bound is crossed.
const text_max: u32 = file_size_max + 2;
const random_alphabet = "0123456789\n\n\r +-_x:/";

comptime {
    assert(file_size_max == std.fmt.count("{d}\n", .{uid_none}));
    assert(text_max < 32);
}

const Counts = struct {
    iterations: u32 = 0,
    zero: u32 = 0,
    largest: u32 = 0,
    none_refused: u32 = 0,
    past_none_refused: u32 = 0,
    leading_zero: u32 = 0,
    no_newline: u32 = 0,
    too_long: u32 = 0,
    mutated_accepted: u32 = 0,
    mutated_refused: u32 = 0,
    random_accepted: u32 = 0,
    random_refused: u32 = 0,
};

const Text = struct {
    bytes: [text_max]u8 = undefined,
    len: u32 = 0,

    fn slice(text: *const Text) []const u8 {
        assert(text.len <= text_max);
        return text.bytes[0..text.len];
    }

    fn appendByte(text: *Text, byte: u8) void {
        assert(text.len < text_max);
        text.bytes[text.len] = byte;
        text.len += 1;
    }

    /// Writes `value` in decimal and a newline.
    fn writeLine(text: *Text, value: u64) void {
        assert(text.len == 0);
        const written = std.fmt.bufPrint(&text.bytes, "{d}\n", .{value}) catch unreachable;
        text.len = @intCast(written.len);
        assert(text.len >= 2 and text.len <= text_max);
    }
};

/// What the model makes of `bytes`: the user ID, or null when the parser must refuse.
fn model(bytes: []const u8) ?uid_t {
    assert(bytes.len <= text_max);
    if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') return null;
    const digits = bytes[0 .. bytes.len - 1];
    // parseInt takes a sign and underscores, so printing the value back is the real check.
    const value = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (value >= uid_none) return null;
    var printed: [24]u8 = undefined;
    const canonical = std.fmt.bufPrint(&printed, "{d}", .{value}) catch unreachable;
    if (!std.mem.eql(u8, canonical, digits)) return null;
    return @intCast(value);
}

/// A user ID drawn near the edges as often as anywhere.
fn drawId(random: std.Random) u64 {
    return switch (random.uintLessThan(u8, 5)) {
        0 => random.uintAtMost(u64, 9),
        1 => 65534 - 5 + random.uintAtMost(u64, 10),
        2 => uid_none - 4 + random.uintAtMost(u64, 3),
        3 => random.uintAtMost(u64, uid_none - 1),
        else => random.uintAtMost(u64, 999),
    };
}

/// Changes `text` once: a byte changed, put in or taken out, or the newline doubled,
/// dropped or turned into "\r\n".
fn mutate(random: std.Random, text: *Text) void {
    assert(text.len >= 2);
    const before = text.len;
    switch (random.uintLessThan(u8, 4)) {
        0 => text.bytes[random.uintLessThan(u32, text.len)] = random_alphabet[random.uintLessThan(u32, random_alphabet.len)],
        1 => if (text.len < text_max) {
            const at = random.uintAtMost(u32, text.len);
            std.mem.copyBackwards(u8, text.bytes[at + 1 .. text.len + 1], text.bytes[at..text.len]);
            text.bytes[at] = random_alphabet[random.uintLessThan(u32, random_alphabet.len)];
            text.len += 1;
        },
        2 => {
            const at = random.uintLessThan(u32, text.len);
            std.mem.copyForwards(u8, text.bytes[at .. text.len - 1], text.bytes[at + 1 .. text.len]);
            text.len -= 1;
        },
        else => switch (random.uintLessThan(u8, 3)) {
            0 => if (text.len < text_max) text.appendByte('\n'),
            1 => text.len -= 1,
            else => if (text.len < text_max) {
                text.bytes[text.len - 1] = '\r';
                text.appendByte('\n');
            },
        },
    }
    assert(text.len + 1 >= before and text.len <= before + 1);
}

/// Parses `text` and checks the answer against the model. Returns whether it was accepted.
fn check(text: *const Text) Error!bool {
    const want = model(text.slice());
    const got = overflow_user.parse(text.slice()) catch |err| {
        assert(err == error.OverflowUidMalformed);
        if (want != null) return error.Mismatch;
        return false;
    };
    if (want == null or want.? != got) return error.Mismatch;
    return true;
}

/// Counts what a refused text shows, so the run can say it reached each refusal.
fn countRefusal(counts: *Counts, bytes: []const u8) void {
    if (bytes.len > file_size_max) counts.too_long += 1;
    if (bytes.len > 0 and bytes[bytes.len - 1] != '\n') counts.no_newline += 1;
    if (bytes.len > 2 and bytes[0] == '0' and std.ascii.isDigit(bytes[1])) counts.leading_zero += 1;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    var text: Text = .{};
    switch (random.uintLessThan(u8, 4)) {
        0 => {
            const id = drawId(random);
            text.writeLine(id);
            if (!try check(&text)) return error.Mismatch;
            if (id == 0) counts.zero += 1;
            if (id == uid_none - 1) counts.largest += 1;
        },
        1 => {
            const id: u64 = if (random.boolean()) uid_none else @as(u64, uid_none) + 1 + random.uintAtMost(u64, 10_000_000_000);
            text.writeLine(id);
            if (try check(&text)) return error.Mismatch;
            if (id == uid_none) counts.none_refused += 1 else counts.past_none_refused += 1;
            countRefusal(counts, text.slice());
        },
        2 => {
            text.writeLine(drawId(random));
            mutate(random, &text);
            if (try check(&text)) counts.mutated_accepted += 1 else {
                counts.mutated_refused += 1;
                countRefusal(counts, text.slice());
            }
        },
        else => {
            const len = random.uintAtMost(u32, text_max);
            var index: u32 = 0;
            while (index < len) : (index += 1) {
                text.appendByte(random_alphabet[random.uintLessThan(u32, random_alphabet.len)]);
            }
            if (try check(&text)) counts.random_accepted += 1 else {
                counts.random_refused += 1;
                countRefusal(counts, text.slice());
            }
        },
    }
}

fn reachedAll(counts: *const Counts) bool {
    return counts.zero > 0 and counts.largest > 0 and counts.none_refused > 0 and
        counts.past_none_refused > 0 and counts.leading_zero > 0 and counts.no_newline > 0 and
        counts.too_long > 0 and counts.mutated_accepted > 0 and counts.mutated_refused > 0 and
        counts.random_accepted > 0 and counts.random_refused > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x0f10_0e5e_0f10_0e5e);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz overflow_user: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz overflow_user: seed={d} zero={d} largest={d} none={d} past={d} leading zero={d} no newline={d} too long={d} mutated accepted={d} refused={d} random accepted={d} refused={d}\n", .{
        seed,                   counts.zero,           counts.largest,  counts.none_refused,     counts.past_none_refused,
        counts.leading_zero,    counts.no_newline,     counts.too_long, counts.mutated_accepted, counts.mutated_refused,
        counts.random_accepted, counts.random_refused,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
