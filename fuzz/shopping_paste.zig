//! Fuzz target for a pasted shopping list (`cc.users.shopping_paste.parse`).
//!
//! Each iteration writes a paste line by line from a model that knows what each line
//! should give: the inventory's or Multibuy's copy (a name, a tab, an amount, maybe more
//! fields), an empty amount read as one, and the typed forms "Name 100", "Name x100",
//! "Name x 100", "100 Name", "100x Name" and a name alone for one. Amounts are plain or
//! grouped by thousands with each separator the parser names. Lines may start with
//! spaces, end with a carriage return, or be blank. A copied line may carry one fault: an
//! amount of zero, one past the limit, a group of the wrong size, an empty name, a name one
//! byte too long, a control byte or a byte that isn't UTF-8 in the name; each must be kept as unreadable, never
//! dropped. Every line's number, name and amount are checked against the model. A paste
//! at exactly the line limit is read whole; one line more, or one byte past the size
//! limit, is refused by name.
//!
//! The run fails with `error.LimitMissed` unless every form, fault and refusal came up and
//! a name at its size limit was read. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");
const paste_mod = cc.users.shopping_paste;

const size_max = paste_mod.paste_size_max;
const lines_max = paste_mod.lines_max;
const quantity_max = paste_mod.quantity_max;
const name_max = paste_mod.name_size_max;

pub const Error = error{ Mismatch, LimitMissed };

const Form = enum(u8) { tab, tab_empty, typed_end, typed_x, typed_x_space, typed_start, typed_start_x, typed_alone };
const Fault = enum(u8) { zero, over, bad_group, empty_name, long_name, control, bad_utf8 };
const Mode = enum(u8) { normal, full, too_many, too_long };

/// What one line should give: its number, its name's place in the text, its amount (0
/// for unreadable).
const Expect = struct { number: u16, start: u32, len: u32, amount: u64 };

const Paste = struct {
    bytes: [size_max + 64]u8 = undefined,
    len: u32 = 0,
    expects: [lines_max + 1]Expect = undefined,
    count: u32 = 0,
    number: u16 = 0,

    fn add(paste: *Paste, piece: []const u8) void {
        assert(paste.len + piece.len <= paste.bytes.len);
        @memcpy(paste.bytes[paste.len..][0..piece.len], piece);
        paste.len += @intCast(piece.len);
    }

    fn slice(paste: *const Paste) []const u8 {
        assert(paste.len <= paste.bytes.len);
        return paste.bytes[0..paste.len];
    }
};

const Counts = struct {
    iterations: u32 = 0,
    forms: [std.enums.values(Form).len]u32 = @splat(0),
    faults: [std.enums.values(Fault).len]u32 = @splat(0),
    modes: [std.enums.values(Mode).len]u32 = @splat(0),
    longest_name: bool = false,
};

// Letters without x, so no word of a name is read as an amount or its x; and a few bytes
// a page must escape.
const name_bytes = "abcdefghijklmnopqrstuvwyzABCDEFGHIJKLMNOPQRSTUVWYZ<&'\"-";

/// Writes a name of `len` bytes in words of letters, and answers where it starts.
fn writeName(random: std.Random, paste: *Paste, len: u32) u32 {
    assert(len >= 1 and len <= name_max + 1);
    assert(paste.len + len <= paste.bytes.len);
    const start = paste.len;
    for (0..len) |at| {
        // A space only inside, never twice running, so the name reads back as written.
        const space = at > 0 and at + 1 < len and paste.bytes[paste.len - 1] != ' ' and random.uintLessThan(u8, 6) == 0;
        const byte: u8 = if (space) ' ' else name_bytes[random.uintLessThan(usize, name_bytes.len)];
        paste.add(&.{byte});
    }
    return start;
}

/// Writes `value` plain or grouped by thousands with one separator; `spaced` allows the
/// separators that hold a space, which only a copied line can carry.
fn writeAmount(random: std.Random, paste: *Paste, value: u64, spaced: bool) void {
    assert(value >= 1 and value <= quantity_max);
    assert(paste.len + 64 <= paste.bytes.len);
    var digits: [24]u8 = undefined;
    const plain = std.fmt.bufPrint(&digits, "{d}", .{value}) catch unreachable;
    const separators = [_][]const u8{ ",", ".", "'", " ", "\u{a0}", "\u{202f}" };
    const choices: u32 = if (spaced) separators.len else 3;
    if (plain.len <= 3 or random.boolean()) return paste.add(plain);
    const separator = separators[random.uintLessThan(u32, choices)];
    const first = plain.len % 3;
    if (first > 0) paste.add(plain[0..first]);
    var at: usize = first;
    while (at < plain.len) : (at += 3) {
        if (at > 0) paste.add(separator);
        paste.add(plain[at..][0..3]);
    }
}

fn drawValue(random: std.Random, short: bool) u64 {
    comptime assert(quantity_max > 100_000);
    const value: u64 = if (short) random.intRangeAtMost(u64, 1, 999) else switch (random.uintLessThan(u8, 8)) {
        0 => quantity_max,
        1 => 1,
        2 => random.intRangeAtMost(u64, 1, quantity_max),
        else => random.intRangeAtMost(u64, 1, 100_000),
    };
    assert(value >= 1 and value <= quantity_max);
    return value;
}

/// Writes one copied line with a fault; its amount reads as 0.
fn writeFault(random: std.Random, paste: *Paste, fault: Fault) Expect {
    assert(paste.len + name_max + 96 <= paste.bytes.len);
    const line_start = paste.len;
    var start = paste.len;
    var len: u32 = switch (fault) {
        .empty_name => 0,
        .long_name => name_max + 1,
        else => random.intRangeAtMost(u32, 1, 12),
    };
    if (len > 0) start = writeName(random, paste, len);
    if (fault == .control) {
        paste.add(&.{if (random.boolean()) 0x01 else 0x7f});
        len += 1;
    }
    if (fault == .bad_utf8) {
        // A lone byte past ASCII: a continuation, a lead with nothing after, or never valid.
        const bytes = [_]u8{ 0x80, 0xc3, 0xff };
        paste.add(&.{bytes[random.uintLessThan(usize, bytes.len)]});
        len += 1;
    }
    paste.add("\t");
    switch (fault) {
        .zero => paste.add("0"),
        .over => paste.add("1000000000001"),
        .bad_group => paste.add(if (random.boolean()) "1,00" else "12.3456"),
        else => writeAmount(random, paste, drawValue(random, false), true),
    }
    assert(start >= line_start);
    return .{ .number = paste.number, .start = start, .len = len, .amount = 0 };
}

/// Writes one line in `form`, readable, and answers what it should give.
fn writeForm(random: std.Random, paste: *Paste, form: Form, short: bool) Expect {
    assert(paste.len + name_max + 96 <= paste.bytes.len);
    const len: u32 = if (short) random.intRangeAtMost(u32, 1, 3) else if (random.uintLessThan(u8, 16) == 0) name_max else random.intRangeAtMost(u32, 1, 30);
    const value = if (form == .tab_empty or form == .typed_alone) 1 else drawValue(random, short);
    var start: u32 = 0;
    switch (form) {
        .tab, .tab_empty => {
            start = writeName(random, paste, len);
            paste.add(if (random.boolean()) "\t" else " \t ");
            if (form == .tab) writeAmount(random, paste, value, true);
            if (!short and random.uintLessThan(u8, 4) == 0) paste.add("\tMaterial\t\t10 m3");
        },
        .typed_end, .typed_x, .typed_x_space => {
            start = writeName(random, paste, len);
            paste.add(switch (form) {
                .typed_end => " ",
                .typed_x => if (random.boolean()) " x" else " X",
                else => " x ",
            });
            writeAmount(random, paste, value, false);
        },
        .typed_start, .typed_start_x => {
            writeAmount(random, paste, value, false);
            paste.add(if (form == .typed_start_x) "x " else " ");
            start = writeName(random, paste, len);
        },
        .typed_alone => start = writeName(random, paste, len),
    }
    return .{ .number = paste.number, .start = start, .len = len, .amount = value };
}

/// Writes one line, maybe after a blank one, and notes what it should give.
fn writeLine(random: std.Random, paste: *Paste, counts: *Counts, short: bool) void {
    assert(paste.count <= lines_max);
    assert(paste.len + name_max + 128 <= paste.bytes.len);
    if (!short and random.uintLessThan(u8, 8) == 0) {
        paste.add(if (random.boolean()) "\n" else "  \t\r\n");
        paste.number += 1;
    }
    paste.number += 1;
    if (!short) {
        for (0..random.uintLessThan(u8, 3)) |_| paste.add(" ");
    }
    const faulty = !short and random.uintLessThan(u8, 5) == 0;
    var expect: Expect = undefined;
    if (faulty) {
        const fault = random.enumValue(Fault);
        counts.faults[@backingInt(fault)] += 1;
        expect = writeFault(random, paste, fault);
    } else {
        const form = random.enumValue(Form);
        counts.forms[@backingInt(form)] += 1;
        expect = writeForm(random, paste, form, short);
        if (expect.len == name_max) counts.longest_name = true;
    }
    paste.add(if (random.boolean()) "\n" else "\r\n");
    paste.expects[paste.count] = expect;
    paste.count += 1;
}

/// Compares what the parser read with the model, line by line.
fn check(paste: *const Paste, read: *const paste_mod.Paste) Error!void {
    assert(paste.count <= lines_max);
    assert(read.count <= lines_max);
    if (read.count != paste.count) return error.Mismatch;
    for (read.slice(), paste.expects[0..paste.count]) |*line, expect| {
        if (line.number != expect.number or line.start != expect.start or line.len != expect.len) return error.Mismatch;
        if (line.amount != expect.amount or line.readable() != (expect.amount > 0)) return error.Mismatch;
        // A name never keeps the spaces around it.
        const name = read.nameOf(paste.slice(), line);
        if (name.len > 0 and (name[0] == ' ' or name[name.len - 1] == ' ')) return error.Mismatch;
    }
}

const static = struct {
    var paste: Paste = .{};
    var read: paste_mod.Paste = .{};
};

fn step(random: std.Random, counts: *Counts) Error!void {
    const paste = &static.paste;
    paste.* = .{};
    const mode: Mode = if (random.uintLessThan(u8, 32) == 0) random.enumValue(Mode) else .normal;
    counts.modes[@backingInt(mode)] += 1;
    switch (mode) {
        .normal => for (0..random.uintLessThan(u32, 30)) |_| writeLine(random, paste, counts, false),
        .full, .too_many => for (0..lines_max) |_| writeLine(random, paste, counts, true),
        .too_long => {
            @memset(paste.bytes[0 .. size_max + 1], 'a');
            paste.len = size_max + 1;
        },
    }
    if (mode == .too_many) paste.add("a\n");
    assert(mode == .too_long or mode == .too_many or paste.len <= size_max);
    const result = paste_mod.parse(paste.slice(), &static.read);
    switch (mode) {
        .too_long => if (result != error.PasteTooLong) return error.Mismatch,
        .too_many => if (result != error.PasteTooManyLines) return error.Mismatch,
        .normal, .full => {
            result catch return error.Mismatch;
            try check(paste, &static.read);
        },
    }
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x5a57_e11e);
    const random = prng.random();
    var counts: Counts = .{};
    const iterations = cc.constants.fuzz_iterations_max / 8;
    comptime assert(iterations >= 1000);
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        try step(random, &counts);
    }
    assert(counts.iterations == iterations);
    if (!counts.longest_name) return error.LimitMissed;
    for (counts.forms) |count| if (count == 0) return error.LimitMissed;
    for (counts.faults) |count| if (count == 0) return error.LimitMissed;
    for (counts.modes) |count| if (count == 0) return error.LimitMissed;
    std.debug.print("fuzz shopping_paste: {d} iterations, {d} full, {d} refused\n", .{
        counts.iterations,
        counts.modes[@backingInt(Mode.full)],
        counts.modes[@backingInt(Mode.too_many)] + counts.modes[@backingInt(Mode.too_long)],
    });
}
