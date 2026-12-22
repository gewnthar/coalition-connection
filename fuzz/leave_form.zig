//! Fuzz target for the account page's leave form (`cc.live.leave_form.parseForm`).
//!
//! Each iteration draws a form body as a browser would post it, with at most a few faults,
//! and checks the answer against a model that knows the rules from the doc comments: the
//! action is "end" or "save"; a save has a first and last day as "YYYY-MM-DD" from 1970 to
//! 2199, the last not before the first and fewer than `days_max` days after it; and a note
//! that decodes to at most twice its limit, is valid UTF-8, and once its outer spaces are
//! trimmed holds at most `note_size_max` bytes and no refused character. The checks run in
//! that order. Days come from day numbers through `civilFromDays`, so the model never calls
//! the parser's own date arithmetic. Fields come in any order, each sometimes missing or
//! named twice; dates valid, with a day or month out of range, a year outside, a byte
//! changed, or the wrong length; notes of letters, spaces and two-byte letters at any
//! length past the limits, sometimes with a control or bidirectional character, a broken
//! UTF-8 byte or a bad escape.
//!
//! The run fails with `error.LimitMissed` unless every outcome came up, and the longest
//! leave and the longest note were taken. Every loop is bounded; a failing seed replays
//! exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const leave_form = cc.live.leave_form;
const civil = cc.tz.civil;
const days_max: i64 = cc.users.leave.days_max;
const note_max: u32 = cc.users.leave.note_size_max;
/// Decoded note bytes the form takes before trimming.
const note_field_max: u32 = 2 * note_max;
/// The first and last days a date may name: 1970-01-01 and 2199-12-31.
const day_min: i64 = 0;
const day_max: i64 = 84_005;
const body_size: u32 = 8192;

pub const Error = error{ Mismatch, LimitMissed };

const Outcome = enum(u8) {
    end,
    save,
    field_missing,
    field_invalid,
    date_invalid,
    end_before_start,
    leave_too_long,
    note_not_utf8,
    note_too_long,
    note_character_refused,
};

const Counts = struct {
    iterations: u32 = 0,
    outcomes: [std.enums.values(Outcome).len]u32 = @splat(0),
    longest_leave: u32 = 0,
    longest_note: u32 = 0,
};

const Body = struct {
    bytes: [body_size]u8 = undefined,
    len: u32 = 0,

    fn add(body: *Body, text: []const u8) void {
        assert(body.len + text.len <= body_size);
        @memcpy(body.bytes[body.len..][0..text.len], text);
        body.len += @intCast(text.len);
        assert(body.len <= body_size);
    }
};

/// A field as drawn: its raw text, and what the model expects of it.
const Drawn = struct {
    text: [3 * note_field_max + 16]u8 = undefined,
    len: u32 = 0,
    /// The field's own fault, in the order the parser meets it; null when it is good.
    fault: ?Outcome = null,
    /// A date's day number when it is good.
    day: i64 = 0,
    /// A note's length once trimmed, when it is good.
    note_len: u32 = 0,

    fn slice(drawn: *const Drawn) []const u8 {
        assert(drawn.len <= drawn.text.len);
        assert(drawn.fault != .save and drawn.fault != .end);
        return drawn.text[0..drawn.len];
    }

    fn add(drawn: *Drawn, text: []const u8) void {
        assert(drawn.len + text.len <= drawn.text.len);
        const before = drawn.len;
        @memcpy(drawn.text[drawn.len..][0..text.len], text);
        drawn.len += @intCast(text.len);
        assert(std.mem.eql(u8, drawn.text[before..drawn.len], text));
    }
};

/// A date: a good one, or one with a fault the parser must name.
fn drawDate(random: std.Random, drawn: *Drawn, day: i64) void {
    drawn.* = .{};
    assert(day >= day_min and day <= day_max);
    const date = civil.civilFromDays(day);
    var year: u32 = @intCast(date.year);
    var month: u32 = date.month;
    var day_of_month: u32 = date.day;
    switch (random.uintLessThan(u8, 16)) {
        0 => month = random.uintLessThan(u32, 2) * 13,
        1 => day_of_month = if (random.boolean()) 0 else @as(u32, civil.monthLength(date.year, date.month)) + 1,
        2 => year = if (random.boolean()) random.intRangeAtMost(u32, 0, 1969) else random.intRangeAtMost(u32, 2200, 9999),
        else => {},
    }
    var buffer: [16]u8 = undefined;
    const text = std.mem.print(&buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year, month, day_of_month }) catch unreachable;
    drawn.add(text);
    const good = year == date.year and month == date.month and day_of_month == date.day;
    drawn.fault = if (good) null else .date_invalid;
    drawn.day = day;
    if (random.uintLessThan(u8, 16) == 0) {
        // A byte changed for one that is no digit, or the field cut or grown.
        if (random.boolean()) {
            drawn.text[random.uintLessThan(u32, drawn.len)] = "/x+ "[random.uintLessThan(u8, 4)];
        } else {
            drawn.len = random.uintLessThan(u32, 11);
            if (drawn.len == 10) {
                drawn.len = 11;
                drawn.text[10] = '0';
            }
        }
        drawn.fault = .date_invalid;
    }
    assert(drawn.len <= 11);
    assert(drawn.fault != null or drawn.len == 10);
}

/// A note, percent-encoded as a browser would, with the fault the model expects of it: a
/// core of letters, spaces and two-byte letters with no space at either end, spaces around
/// it, and sometimes one refused character or broken byte in place of one of its bytes.
fn drawNote(random: std.Random, drawn: *Drawn) void {
    drawn.* = .{};
    var decoded: [note_field_max + 8]u8 = undefined;
    const lengths = [_]u32{ random.uintAtMost(u32, note_max + 4), note_max, note_max + 1, 0 };
    const core: u32 = lengths[random.uintLessThan(u32, lengths.len)];
    const lead: u32 = random.uintLessThan(u32, 4);
    var trail: u32 = random.uintLessThan(u32, 4);
    // Sometimes enough spaces after it to pass what the form decodes, or to just fit.
    if (random.uintLessThan(u8, 8) == 0) trail = note_field_max - core - lead + random.uintLessThan(u32, 2);
    const len = lead + core + trail;
    assert(len <= decoded.len);
    @memset(decoded[0..len], ' ');
    var at: u32 = lead;
    while (at < lead + core) {
        assert(at < len);
        const room = lead + core - at;
        const pick = random.uintLessThan(u8, 16);
        const edge = at == lead or room <= 2;
        if (!edge and pick == 0) {
            at += 1; // A space inside.
        } else if (pick < 4 and room >= 3) {
            @memcpy(decoded[at..][0..2], "\u{e9}");
            at += 2;
        } else {
            decoded[at] = "abcXYZ019&=+%.,!?'\"<>"[random.uintLessThan(u8, 21)];
            at += 1;
        }
    }
    var refused = false;
    var broken: bool = undefined;
    if (core > 0 and random.uintLessThan(u8, 4) == 0) {
        // One byte of the core replaced: a control, a byte no UTF-8 holds, or the first
        // byte of U+202E, which needs its next two, so the latter is broken UTF-8 too.
        const place = lead + random.uintLessThan(u32, core);
        const fault = random.uintLessThan(u8, 3);
        decoded[place] = switch (fault) {
            0 => '\n',
            1 => 0xff,
            else => 0x80,
        };
        refused = fault == 0;
    } else if (core >= 4 and random.uintLessThan(u8, 4) == 0) {
        // U+202E whole, over three letters in the middle of the core.
        const place = lead + 1 + random.uintLessThan(u32, core - 3);
        @memcpy(decoded[place..][0..3], "\u{202e}");
        refused = true;
    }
    // A byte replaced in a two-byte letter may break it, or make another letter of it.
    broken = !std.unicode.utf8ValidateSlice(decoded[0..len]);
    encode(random, drawn, decoded[0..len]);
    const trimmed = std.mem.trim(u8, decoded[0..len], " ");
    drawn.note_len = @intCast(trimmed.len);
    drawn.fault = if (len > note_field_max)
        .note_too_long
    else if (broken)
        .note_not_utf8
    else if (trimmed.len > note_max)
        .note_too_long
    else if (refused)
        .note_character_refused
    else
        null;
    if (random.uintLessThan(u8, 32) == 0) {
        // A '%' with no two hex digits after it, met once the note's bytes are decoded.
        drawn.add("%G");
        drawn.fault = if (len >= note_field_max) .note_too_long else .field_invalid;
    }
    assert(drawn.len >= len);
}

/// `decoded` as form text: letters and digits as they are, a space as '+' or "%20", and
/// every other byte as "%XX" in either case.
fn encode(random: std.Random, drawn: *Drawn, decoded: []const u8) void {
    assert(decoded.len <= note_field_max + 8);
    const hex_upper = "0123456789ABCDEF";
    const hex_lower = "0123456789abcdef";
    for (decoded) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            drawn.add(&.{byte});
        } else if (byte == ' ' and random.boolean()) {
            drawn.add("+");
        } else {
            const hex = if (random.boolean()) hex_upper else hex_lower;
            drawn.add(&.{ '%', hex[byte >> 4], hex[byte & 0xf] });
        }
    }
    assert(drawn.len >= decoded.len);
}

const Fields = struct {
    action: Drawn = .{},
    start: Drawn = .{},
    end: Drawn = .{},
    note: Drawn = .{},
    /// For each field: 0 missing, 1 once, 2 named twice.
    times: [4]u8 = @splat(1),
};

/// The outcome the rules give for `fields`, checked in the parser's order.
fn expect(fields: *const Fields) Outcome {
    assert(fields.times[0] <= 2);
    assert(fields.times[3] <= 2);
    const action = fields.action.slice();
    if (fields.times[0] == 0) return .field_missing;
    if (fields.times[0] == 2) return .field_invalid;
    if (std.mem.eql(u8, action, "end")) return .end;
    if (!std.mem.eql(u8, action, "save")) return .field_invalid;
    for ([_]*const Drawn{ &fields.start, &fields.end }, 1..) |date, index| {
        if (fields.times[index] == 0) return .field_missing;
        if (fields.times[index] == 2) return .field_invalid;
        if (date.fault) |fault| return fault;
    }
    if (fields.end.day < fields.start.day) return .end_before_start;
    if (fields.end.day - fields.start.day >= days_max) return .leave_too_long;
    if (fields.times[3] == 0) return .field_missing;
    if (fields.times[3] == 2) return .field_invalid;
    return fields.note.fault orelse .save;
}

fn writeBody(random: std.Random, fields: *const Fields, body: *Body) void {
    const names = [4][]const u8{ "action=", "start=", "end=", "note=" };
    const values = [4]*const Drawn{ &fields.action, &fields.start, &fields.end, &fields.note };
    var order: [4]u8 = .{ 0, 1, 2, 3 };
    random.shuffle(u8, &order);
    for (order) |which| {
        var time: u8 = 0;
        while (time < fields.times[which]) : (time += 1) {
            assert(time < 2);
            if (body.len > 0) body.add("&");
            body.add(names[which]);
            body.add(values[which].slice());
        }
    }
    // Fields the form never sends are passed over.
    if (random.uintLessThan(u8, 8) == 0) body.add("&other=1");
    assert(body.len <= body_size);
}

fn step(random: std.Random, counts: *Counts) Error!void {
    var fields: Fields = .{};
    const actions = [_][]const u8{ "save", "save", "save", "save", "save", "save", "end", "stop", "", "sav" };
    fields.action.add(actions[random.uintLessThan(u32, actions.len)]);
    const first = random.intRangeAtMost(i64, day_min, day_max);
    const spans = [_]i64{ random.intRangeAtMost(i64, -40, days_max + 40), days_max - 1, days_max, -1 };
    const last = std.math.clamp(first + spans[random.uintLessThan(u32, spans.len)], day_min, day_max);
    drawDate(random, &fields.start, first);
    drawDate(random, &fields.end, if (random.uintLessThan(u8, 8) == 0) random.intRangeAtMost(i64, day_min, day_max) else last);
    drawNote(random, &fields.note);
    for (&fields.times) |*times| {
        const draw = random.uintLessThan(u8, 40);
        times.* = if (draw == 0) 0 else if (draw == 1) 2 else 1;
    }
    var body: Body = .{};
    writeBody(random, &fields, &body);
    const wanted = expect(&fields);
    assert(body.len <= body_size);
    assert(wanted != .save or fields.start.fault == null);
    const got: Outcome = if (leave_form.parseForm(body.bytes[0..body.len])) |parsed| switch (parsed) {
        .end => .end,
        .save => |save| outcome: {
            if (save.first_day != fields.start.day or save.last_day != fields.end.day) return error.Mismatch;
            if (save.note.len != fields.note.note_len) return error.Mismatch;
            const span: u32 = @intCast(save.last_day - save.first_day + 1);
            counts.longest_leave = @max(counts.longest_leave, span);
            counts.longest_note = @max(counts.longest_note, save.note.len);
            break :outcome .save;
        },
    } else |err| switch (err) {
        error.FieldMissing => .field_missing,
        error.FieldInvalid => .field_invalid,
        error.DateInvalid => .date_invalid,
        error.EndBeforeStart => .end_before_start,
        error.LeaveTooLong => .leave_too_long,
        error.NoteNotUtf8 => .note_not_utf8,
        error.NoteTooLong => .note_too_long,
        error.NoteCharacterRefused => .note_character_refused,
    };
    if (got != wanted) {
        std.debug.print("fuzz leave_form: wanted {t}, got {t} for \"{s}\"\n", .{ wanted, got, body.bytes[0..body.len] });
        return error.Mismatch;
    }
    counts.outcomes[@backingInt(got)] += 1;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x1ea7_e000_1ea7_e000);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz leave_form: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    var total: u32 = 0;
    for (counts.outcomes) |count| total += count;
    // Every iteration ended in exactly one outcome.
    assert(total == counts.iterations);
    std.debug.print("fuzz leave_form: seed={d} outcomes={any} longest leave={d} longest note={d}\n", .{
        seed, counts.outcomes, counts.longest_leave, counts.longest_note,
    });
    for (counts.outcomes) |count| if (count == 0) return error.LimitMissed;
    if (counts.longest_leave != days_max or counts.longest_note != note_max) return error.LimitMissed;
}
