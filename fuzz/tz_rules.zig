//! Fuzz target for the time zone parsers: TZif files (`cc.tz.tzif.parse`) and the POSIX
//! rule in their footer (`cc.tz.posix.parse`), with the daylight-saving changes a parsed
//! rule gives (`cc.tz.posix.changesInYear`).
//!
//! Each iteration draws a file from a model: version 2 or 3, a version 1 block of random
//! bytes to skip, up to `transitions_max` transitions in order between 1800 and 2200, up to
//! `types_max` local time types with offsets up to RFC 8536's bounds, up to 256
//! abbreviation bytes, and a footer written from a drawn rule: names bare or between `<`
//! and `>`, offsets with or without a sign, minutes and seconds, hours padded to three
//! digits, daylight time with or without its own offset, and `Mm.w.d` dates with or without
//! a time from -167 to 167 hours. Counts and values sit at their limits a quarter of the
//! time each. About half the files then get exactly one fault, and the model names the one
//! error it must give:
//!
//!   - in the headers: a changed magic byte, a version other than 2 or 3, a second version
//!     that differs from the first, leap seconds, or a count past its limit or zero;
//!   - in the data: a transition outside 1800 to 2200 or not after the one before, a type
//!     index past the types, an offset past the bounds, a daylight flag above 1, an
//!     abbreviation index past the bytes;
//!   - in the footer: a missing or trailing newline, bytes after it, a rule past 64 bytes,
//!     a name under three letters or left open, an offset missing or with hours past 24 or
//!     minutes or seconds past 59, daylight time without dates, a date in the `Jn` or `n`
//!     form or led by another letter, a month, week or weekday out of range, a change time
//!     past 167 hours, a missing comma, or text after the last date;
//!   - anywhere: the file cut short, which is `Truncated` before the footer and
//!     `FooterMissing` in it.
//!
//! An accepted file must give back the model's transitions, types and rule exactly, and the
//! footer alone must give `posix.parse` the same rule or error. Each change a parsed rule
//! gives is checked against the calendar: its local midnight falls on the rule's weekday in
//! the rule's week of the month, found by counting from 1970-01-01, a Thursday. Some files,
//! and some of the real zones the app carries, get random bytes changed instead: they may
//! be refused with any error, but whatever is accepted must stay inside every bound.
//!
//! The run fails with `error.LimitMissed` unless every outcome came up and files with the
//! most transitions, types and abbreviation bytes, transitions at 1800 and 2200 and offsets
//! at both bounds were accepted. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const tzif = cc.tz.tzif;
const posix = cc.tz.posix;
const civil = cc.tz.civil;
const zones = cc.tz.zones;

pub const Error = error{ Mismatch, LimitMissed };

const transitions_max: u32 = tzif.transitions_max;
const types_max: u32 = tzif.types_max;
/// tzif.zig's limit on abbreviation bytes, which it keeps private.
const chars_max: u32 = 256;
const header_size: u32 = 44;
const footer_max: u32 = posix.footer_size_max;
/// Footers run to twice the longest the parsers take.
const footer_text_max: u32 = 2 * footer_max;
/// The version 1 block's counts stay small: the parser only skips it.
const v1_size_max: u32 = 4 * 5 + 2 * 6 + 4 + 2 * 8 + 2 + 2;
const trailing_max: u32 = 4;
const file_max: u32 = 2 * header_size + v1_size_max + transitions_max * 9 + types_max * 6 +
    chars_max + 2 * types_max + footer_text_max + 2 + trailing_max;
/// Room for the largest zone file the app carries (2,464 bytes in release 2026f).
const zone_copy_max: u32 = 4096;
const offset_hours_max: u32 = 24;
const rule_hours_max: u32 = 167;
const rule_time_default: i32 = 7200;
const seconds_per_day: i64 = civil.seconds_per_day;
const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
const quoted_alphabet = letters ++ "0123456789+-";

comptime {
    assert(transitions_max == 256);
    assert(types_max == 16);
    assert(footer_max == 64);
    assert(file_max <= 4096);
}

/// Indexes into a header's six counts, in the order RFC 8536 writes them.
const count_isut: u32 = 0;
const count_isstd: u32 = 1;
const count_leap: u32 = 2;
const count_time: u32 = 3;
const count_type: u32 = 4;
const count_char: u32 = 5;

const Outcome = enum(u8) {
    accepted_no_rule,
    accepted_standard,
    accepted_dst,
    truncated,
    magic_invalid,
    version_unsupported,
    counts_invalid,
    leap_seconds_unsupported,
    transitions_unordered,
    transition_out_of_range,
    type_index_invalid,
    type_invalid,
    footer_missing,
    trailing_bytes,
    footer_too_long,
    footer_name_invalid,
    footer_offset_invalid,
    footer_rule_invalid,
    footer_rule_unsupported,
    footer_trailing,
};
const outcome_count: u32 = std.enums.values(Outcome).len;

/// Exhaustive, so a new error in either parser fails to compile here until it is fuzzed.
fn outcomeOf(err: tzif.Error) Outcome {
    return switch (err) {
        error.Truncated => .truncated,
        error.MagicInvalid => .magic_invalid,
        error.VersionUnsupported => .version_unsupported,
        error.CountsInvalid => .counts_invalid,
        error.LeapSecondsUnsupported => .leap_seconds_unsupported,
        error.TransitionsUnordered => .transitions_unordered,
        error.TransitionOutOfRange => .transition_out_of_range,
        error.TypeIndexInvalid => .type_index_invalid,
        error.TypeInvalid => .type_invalid,
        error.FooterMissing => .footer_missing,
        error.TrailingBytes => .trailing_bytes,
        error.FooterTooLong => .footer_too_long,
        error.FooterNameInvalid => .footer_name_invalid,
        error.FooterOffsetInvalid => .footer_offset_invalid,
        error.FooterRuleInvalid => .footer_rule_invalid,
        error.FooterRuleUnsupported => .footer_rule_unsupported,
        error.FooterTrailing => .footer_trailing,
    };
}

fn acceptedOutcome(rule: ?posix.Rule) Outcome {
    const some = rule orelse return .accepted_no_rule;
    return if (some.dst == null) .accepted_standard else .accepted_dst;
}

fn Bytes(comptime capacity: u32) type {
    return struct {
        const Self = @This();
        buffer: [capacity]u8 = undefined,
        len: u32 = 0,

        fn slice(self: *const Self) []const u8 {
            assert(self.len <= capacity);
            return self.buffer[0..self.len];
        }

        fn push(self: *Self, byte: u8) void {
            assert(self.len < capacity);
            self.buffer[self.len] = byte;
            self.len += 1;
        }

        fn append(self: *Self, bytes: []const u8) void {
            assert(self.len + bytes.len <= capacity);
            @memcpy(self.buffer[self.len..][0..bytes.len], bytes);
            self.len += @intCast(bytes.len);
        }

        fn int(self: *Self, comptime T: type, value: T) void {
            var bytes: [@divExact(@typeInfo(T).int.bits, 8)]u8 = undefined;
            std.mem.writeInt(T, &bytes, value, .big);
            self.append(&bytes);
        }
    };
}

const Footer = Bytes(footer_text_max);
const File = Bytes(file_max);

const Model = struct {
    version: u8,
    v1_counts: [6]u32,
    /// The second header's counts as written; a fault may set one past the data.
    counts: [6]u32,
    time_count: u32,
    transitions: [transitions_max]i64,
    transition_types: [transitions_max]u8,
    type_count: u32,
    utoffs: [types_max]i32,
    is_dst: [types_max]u8,
    abbreviations: [types_max]u8,
    char_count: u32,
    isstd_count: u32,
    isut_count: u32,
    /// The footer's text, without its two newlines.
    footer: Footer,
    rule: ?posix.Rule,
    footer_outcome: Outcome,
};

const FileFault = enum(u8) {
    none,
    magic_first,
    version_first,
    magic_second,
    version_second,
    leap,
    time_over,
    type_zero,
    type_over,
    char_zero,
    char_over,
    isstd_mismatch,
    isut_mismatch,
    transition_out_of_range,
    transitions_unordered,
    type_index,
    type_utoff,
    type_is_dst,
    type_abbreviation,
    cut,
    trailing,
    footer_missing,
    footer_too_long,
};

/// Faults from `dst_name_short` on need daylight time in the rule.
const FooterFault = enum(u8) {
    none,
    std_name_short,
    std_name_unclosed,
    std_offset_missing,
    std_hours,
    std_minutes,
    std_seconds,
    dst_name_short,
    dst_hours,
    dst_rules_missing,
    rule_letter,
    rule_julian,
    rule_month,
    rule_week,
    rule_day,
    rule_time_hours,
    rule_time_minutes,
    rule_comma,
    trailing,
};

fn footerFaultOutcome(fault: FooterFault) Outcome {
    assert(fault != .none);
    return switch (fault) {
        .none => unreachable,
        .std_name_short, .std_name_unclosed, .dst_name_short => .footer_name_invalid,
        .std_offset_missing, .std_hours, .std_minutes, .std_seconds, .dst_hours => .footer_offset_invalid,
        .rule_julian => .footer_rule_unsupported,
        .trailing => .footer_trailing,
        .dst_rules_missing, .rule_letter, .rule_month, .rule_week, .rule_day => .footer_rule_invalid,
        .rule_time_hours, .rule_time_minutes, .rule_comma => .footer_rule_invalid,
    };
}

const Counts = struct {
    iterations: u32 = 0,
    outcomes: [outcome_count]u32 = @splat(0),
    zones: u32 = 0,
    flips_accepted: u32 = 0,
    flips_refused: u32 = 0,
    full_transitions: u32 = 0,
    full_types: u32 = 0,
    full_chars: u32 = 0,
    time_min_taken: u32 = 0,
    time_max_taken: u32 = 0,
    utoff_min_taken: u32 = 0,
    utoff_max_taken: u32 = 0,
};

/// The low end, the high end, or anything between, a third of the time each at most.
fn drawCount(random: std.Random, low: u32, high: u32) u32 {
    assert(low <= high);
    return switch (random.uintLessThan(u8, 4)) {
        0 => low,
        1 => high,
        else => random.intRangeAtMost(u32, low, high),
    };
}

fn pick(random: std.Random, alphabet: []const u8) u8 {
    assert(alphabet.len > 0);
    return alphabet[random.uintLessThan(usize, alphabet.len)];
}

fn drawModel(random: std.Random, model: *Model, times_min: u32, char_limit: u32) void {
    assert(times_min <= 2);
    assert(char_limit >= 1 and char_limit <= chars_max);
    model.version = if (random.boolean()) '2' else '3';
    model.v1_counts = .{
        random.uintAtMost(u32, 2), random.uintAtMost(u32, 2),     random.uintAtMost(u32, 2),
        random.uintAtMost(u32, 4), 1 + random.uintAtMost(u32, 1), 1 + random.uintAtMost(u32, 3),
    };
    model.type_count = drawCount(random, 1, types_max);
    model.time_count = drawCount(random, times_min, transitions_max);
    model.char_count = drawCount(random, 1, char_limit);
    model.isstd_count = if (random.boolean()) model.type_count else 0;
    model.isut_count = if (random.boolean()) model.type_count else 0;
    drawTransitions(random, model);
    drawTypes(random, model);
    model.counts = .{ model.isut_count, model.isstd_count, 0, model.time_count, model.type_count, model.char_count };
    assert(v1Size(model.v1_counts) <= v1_size_max);
}

fn drawTransitions(random: std.Random, model: *Model) void {
    assert(model.type_count >= 1 and model.type_count <= types_max);
    assert(model.time_count <= transitions_max);
    const gap_max: i64 = @divFloor(civil.time_max - civil.time_min, transitions_max);
    var at: i64 = civil.time_min;
    if (random.boolean()) at += random.intRangeAtMost(i64, 0, gap_max);
    var index: u32 = 0;
    while (index < model.time_count) : (index += 1) {
        model.transitions[index] = at;
        model.transition_types[index] = @intCast(random.uintLessThan(u32, model.type_count));
        at += random.intRangeAtMost(i64, 1, gap_max);
    }
    if (model.time_count >= 2 and random.boolean()) model.transitions[model.time_count - 1] = civil.time_max;
}

fn drawTypes(random: std.Random, model: *Model) void {
    assert(model.type_count >= 1 and model.type_count <= types_max);
    assert(model.char_count >= 1 and model.char_count <= chars_max);
    var index: u32 = 0;
    while (index < model.type_count) : (index += 1) {
        model.utoffs[index] = switch (random.uintLessThan(u8, 4)) {
            0 => tzif.utoff_min,
            1 => tzif.utoff_max,
            else => random.intRangeAtMost(i32, tzif.utoff_min, tzif.utoff_max),
        };
        model.is_dst[index] = random.uintAtMost(u8, 1);
        model.abbreviations[index] = @intCast(random.uintLessThan(u32, model.char_count));
    }
}

/// The version 1 block's size, as RFC 8536 gives it.
fn v1Size(counts: [6]u32) u32 {
    return counts[count_time] * 5 + counts[count_type] * 6 + counts[count_char] +
        counts[count_leap] * 8 + counts[count_isstd] + counts[count_isut];
}

fn writeHeader(file: *File, version: u8, counts: [6]u32) void {
    const start = file.len;
    file.append("TZif");
    file.push(version);
    const padding: [15]u8 = @splat(0);
    file.append(&padding);
    for (counts) |value| file.int(u32, value);
    assert(file.len == start + header_size);
}

/// Writes the model's file and returns where its footer starts.
fn writeFile(random: std.Random, model: *const Model, file: *File) u32 {
    assert(model.time_count <= transitions_max);
    assert(model.type_count <= types_max);
    file.len = 0;
    writeHeader(file, model.version, model.v1_counts);
    var index: u32 = 0;
    while (index < v1Size(model.v1_counts)) : (index += 1) file.push(random.int(u8));
    writeHeader(file, model.version, model.counts);
    index = 0;
    while (index < model.time_count) : (index += 1) file.int(i64, model.transitions[index]);
    file.append(model.transition_types[0..model.time_count]);
    index = 0;
    while (index < model.type_count) : (index += 1) {
        file.int(i32, model.utoffs[index]);
        file.push(model.is_dst[index]);
        file.push(model.abbreviations[index]);
    }
    index = 0;
    while (index < model.char_count) : (index += 1) file.push(pick(random, letters));
    index = 0;
    while (index < model.isstd_count + model.isut_count) : (index += 1) file.push(random.uintAtMost(u8, 1));
    const footer_start = file.len;
    file.push('\n');
    file.append(model.footer.slice());
    file.push('\n');
    return footer_start;
}

/// Digits of `value`, zero-padded to `width`.
fn writeNumber(footer: *Footer, value: u32, width: u32) void {
    assert(width >= 1 and width <= 3);
    assert(value < std.math.pow(u32, 10, width));
    var divisor: u32 = std.math.pow(u32, 10, width - 1);
    var digit: u32 = 0;
    while (digit < width) : (digit += 1) {
        footer.push(@intCast('0' + (value / divisor) % 10));
        divisor /= 10;
    }
}

fn digitCount(value: u32) u32 {
    assert(value <= 999);
    if (value < 10) return 1;
    if (value < 100) return 2;
    return 3;
}

fn drawField(random: std.Random, max: u32) u32 {
    return switch (random.uintLessThan(u8, 4)) {
        0 => 0,
        1 => max,
        else => random.uintAtMost(u32, max),
    };
}

const NameShape = enum { valid, short, unclosed };

/// Writes a name, bare or quoted, and returns how many bytes it took.
fn writeName(random: std.Random, footer: *Footer, shape: NameShape) u32 {
    const start = footer.len;
    const quoted = shape == .unclosed or random.boolean();
    const length: u32 = if (shape == .short) random.uintAtMost(u32, 2) else random.intRangeAtMost(u32, 3, 6);
    if (quoted) footer.push('<');
    var index: u32 = 0;
    while (index < length) : (index += 1) footer.push(pick(random, if (quoted) quoted_alphabet else letters));
    if (quoted and shape != .unclosed) footer.push('>');
    assert(footer.len >= start + length);
    return footer.len - start;
}

const OffsetFault = enum { none, hours, minutes, seconds };

/// Writes `[+-]hh[:mm[:ss]]` and returns its signed seconds as written.
fn writeOffset(random: std.Random, footer: *Footer, hours_max: u32, fault: OffsetFault) i32 {
    assert(hours_max == offset_hours_max or hours_max == rule_hours_max);
    const negative = random.boolean();
    if (negative) footer.push('-') else if (random.boolean()) footer.push('+');
    const hours = if (fault == .hours) random.intRangeAtMost(u32, hours_max + 1, 999) else drawField(random, hours_max);
    writeNumber(footer, hours, random.intRangeAtMost(u32, digitCount(hours), 3));
    const minutes = if (fault == .minutes) random.intRangeAtMost(u32, 60, 99) else drawField(random, 59);
    const seconds = if (fault == .seconds) random.intRangeAtMost(u32, 60, 99) else drawField(random, 59);
    const with_seconds = seconds != 0 or random.uintLessThan(u8, 4) == 0;
    const with_minutes = with_seconds or minutes != 0 or random.boolean();
    if (with_minutes) {
        footer.push(':');
        writeNumber(footer, minutes, if (minutes < 10) random.intRangeAtMost(u32, 1, 2) else 2);
    }
    if (with_seconds) {
        footer.push(':');
        writeNumber(footer, seconds, if (seconds < 10) random.intRangeAtMost(u32, 1, 2) else 2);
    }
    const total: i32 = @intCast(hours * 3600 + minutes * 60 + seconds);
    return if (negative) -total else total;
}

/// Writes `Mm.w.d[/time]`, or the fault's broken form, and returns the rule as written.
fn writeDateRule(random: std.Random, footer: *Footer, fault: FooterFault) posix.DateRule {
    const placeholder: posix.DateRule = .{ .month = 1, .week = 1, .weekday = 0, .time = 0 };
    switch (fault) {
        .rule_julian => {
            if (random.boolean()) footer.push('J');
            const day = random.uintAtMost(u32, 365);
            writeNumber(footer, day, digitCount(day));
            return placeholder;
        },
        .rule_letter => footer.push(pick(random, "ABKXjm")),
        else => footer.push('M'),
    }
    const month: u32 = switch (fault) {
        .rule_month => if (random.boolean()) 0 else random.intRangeAtMost(u32, 13, 99),
        else => random.intRangeAtMost(u32, 1, 12),
    };
    writeNumber(footer, month, if (month < 10) random.intRangeAtMost(u32, 1, 2) else 2);
    footer.push('.');
    const week: u32 = switch (fault) {
        .rule_week => pick(random, &.{ 0, 6, 7, 8, 9 }),
        else => drawCount(random, 1, 5),
    };
    writeNumber(footer, week, 1);
    footer.push('.');
    const weekday: u32 = if (fault == .rule_day) random.intRangeAtMost(u32, 7, 9) else random.uintAtMost(u32, 6);
    writeNumber(footer, weekday, 1);
    var time: i32 = rule_time_default;
    const time_fault: OffsetFault = switch (fault) {
        .rule_time_hours => .hours,
        .rule_time_minutes => .minutes,
        else => .none,
    };
    if (time_fault != .none or random.boolean()) {
        footer.push('/');
        time = writeOffset(random, footer, rule_hours_max, time_fault);
    }
    return .{ .month = @intCast(month), .week = @intCast(week), .weekday = @intCast(weekday), .time = time };
}

/// Writes the daylight part: its name, maybe its offset, and its two dates.
fn writeDst(random: std.Random, footer: *Footer, fault: FooterFault, std_utoff: i32) posix.Dst {
    const name_length = writeName(random, footer, if (fault == .dst_name_short) .short else .valid);
    var utoff: i32 = std_utoff + 3600;
    // An empty bare name followed by digits would run into the standard offset.
    const with_offset = fault == .dst_hours or (name_length > 0 and random.boolean());
    if (with_offset) utoff = -writeOffset(random, footer, offset_hours_max, if (fault == .dst_hours) .hours else .none);
    const placeholder: posix.DateRule = .{ .month = 1, .week = 1, .weekday = 0, .time = 0 };
    if (fault == .dst_rules_missing) return .{ .utoff = utoff, .start = placeholder, .end = placeholder };
    footer.push(',');
    const start_faulty = random.boolean();
    const start = writeDateRule(random, footer, if (start_faulty) fault else .none);
    footer.push(if (fault == .rule_comma) pick(random, ";. x") else ',');
    const end = writeDateRule(random, footer, if (start_faulty) .none else fault);
    return .{ .utoff = utoff, .start = start, .end = end };
}

fn drawFooter(random: std.Random, model: *Model) void {
    model.footer.len = 0;
    if (random.uintLessThan(u8, 8) == 0) {
        model.rule = null;
        model.footer_outcome = .accepted_no_rule;
        return;
    }
    const fault: FooterFault = if (random.boolean()) .none else random.enumValue(FooterFault);
    const needs_dst = @backingInt(fault) >= @backingInt(FooterFault.dst_name_short);
    const has_dst = needs_dst or (fault != .std_offset_missing and random.boolean());
    const shape: NameShape = switch (fault) {
        .std_name_short => .short,
        .std_name_unclosed => .unclosed,
        else => .valid,
    };
    _ = writeName(random, &model.footer, shape);
    var rule: posix.Rule = .{ .std_utoff = 0, .dst = null };
    const offset_fault: OffsetFault = switch (fault) {
        .std_hours => .hours,
        .std_minutes => .minutes,
        .std_seconds => .seconds,
        else => .none,
    };
    if (fault != .std_offset_missing) rule.std_utoff = -writeOffset(random, &model.footer, offset_hours_max, offset_fault);
    if (has_dst) rule.dst = writeDst(random, &model.footer, fault, rule.std_utoff);
    if (fault == .trailing) model.footer.push(pick(random, " x;,"));
    model.rule = rule;
    model.footer_outcome = if (model.footer.len > footer_max)
        .footer_too_long
    else if (fault == .none)
        acceptedOutcome(rule)
    else
        footerFaultOutcome(fault);
    assert(model.footer.len <= footer_text_max);
}

/// A count other than 0 and `type_count`.
fn countMismatch(random: std.Random, type_count: u32) u32 {
    assert(type_count >= 1 and type_count <= types_max);
    const value = random.int(u32);
    if (value == 0 or value == type_count) return type_count + 1;
    return value;
}

/// Faults made in the model before it is written; returns the outcome they decide.
fn applyModelFault(random: std.Random, model: *Model, fault: FileFault) ?Outcome {
    const max = std.math.maxInt(u32);
    switch (fault) {
        .leap => model.counts[count_leap] = random.intRangeAtMost(u32, 1, max),
        .time_over => model.counts[count_time] = random.intRangeAtMost(u32, transitions_max + 1, max),
        .type_zero => model.counts[count_type] = 0,
        .type_over => model.counts[count_type] = random.intRangeAtMost(u32, types_max + 1, max),
        .char_zero => model.counts[count_char] = 0,
        .char_over => model.counts[count_char] = random.intRangeAtMost(u32, chars_max + 1, max),
        .isstd_mismatch => model.counts[count_isstd] = countMismatch(random, model.type_count),
        .isut_mismatch => model.counts[count_isut] = countMismatch(random, model.type_count),
        .transition_out_of_range, .transitions_unordered, .type_index => return applyTransitionFault(random, model, fault),
        .type_utoff, .type_is_dst, .type_abbreviation => return applyTypeFault(random, model, fault),
        .footer_too_long => {
            model.footer.len = 0;
            const length = random.intRangeAtMost(u32, footer_max + 1, footer_text_max);
            var index: u32 = 0;
            while (index < length) : (index += 1) model.footer.push(random.intRangeAtMost(u8, ' ', '~'));
            return .footer_too_long;
        },
        else => return null,
    }
    return switch (fault) {
        .leap => .leap_seconds_unsupported,
        else => .counts_invalid,
    };
}

fn applyTransitionFault(random: std.Random, model: *Model, fault: FileFault) Outcome {
    assert(model.time_count >= 1);
    const index = random.uintLessThan(u32, model.time_count);
    switch (fault) {
        .transition_out_of_range => {
            model.transitions[index] = if (random.boolean())
                random.intRangeAtMost(i64, std.math.minInt(i64), civil.time_min - 1)
            else
                random.intRangeAtMost(i64, civil.time_max + 1, std.math.maxInt(i64));
            return .transition_out_of_range;
        },
        .transitions_unordered => {
            assert(model.time_count >= 2);
            const later = 1 + random.uintLessThan(u32, model.time_count - 1);
            model.transitions[later] = random.intRangeAtMost(i64, civil.time_min, model.transitions[later - 1]);
            return .transitions_unordered;
        },
        .type_index => {
            model.transition_types[index] = random.intRangeAtMost(u8, @intCast(model.type_count), 255);
            return .type_index_invalid;
        },
        else => unreachable,
    }
}

fn applyTypeFault(random: std.Random, model: *Model, fault: FileFault) Outcome {
    assert(model.type_count >= 1);
    const index = random.uintLessThan(u32, model.type_count);
    switch (fault) {
        .type_utoff => model.utoffs[index] = if (random.boolean())
            random.intRangeAtMost(i32, std.math.minInt(i32), tzif.utoff_min - 1)
        else
            random.intRangeAtMost(i32, tzif.utoff_max + 1, std.math.maxInt(i32)),
        .type_is_dst => model.is_dst[index] = random.intRangeAtMost(u8, 2, 255),
        .type_abbreviation => {
            assert(model.char_count < chars_max);
            model.abbreviations[index] = random.intRangeAtMost(u8, @intCast(model.char_count), 255);
        },
        else => unreachable,
    }
    return .type_invalid;
}

/// Faults made in the written bytes; returns the outcome they decide.
fn applyByteFault(random: std.Random, model: *const Model, file: *File, footer_start: u32, fault: FileFault) ?Outcome {
    assert(footer_start < file.len);
    const second = header_size + v1Size(model.v1_counts);
    switch (fault) {
        .magic_first, .magic_second => {
            const at = random.uintLessThan(u32, 4) + if (fault == .magic_second) second else 0;
            file.buffer[at] ^= random.intRangeAtMost(u8, 1, 255);
            return .magic_invalid;
        },
        .version_first => {
            const byte = random.int(u8);
            file.buffer[4] = if (byte == '2' or byte == '3') byte + 2 else byte;
            return .version_unsupported;
        },
        .version_second => {
            const byte = random.int(u8);
            file.buffer[second + 4] = if (byte != model.version) byte else if (byte == '2') '3' else '2';
            return .version_unsupported;
        },
        .cut => {
            file.len = random.uintLessThan(u32, file.len);
            return if (file.len < footer_start) .truncated else .footer_missing;
        },
        .trailing => {
            const extra = random.intRangeAtMost(u32, 1, trailing_max);
            var index: u32 = 0;
            while (index < extra) : (index += 1) file.push(random.int(u8));
            return if (model.footer.len > footer_max) .footer_too_long else .trailing_bytes;
        },
        .footer_missing => {
            const byte = random.int(u8);
            file.buffer[footer_start] = if (byte == '\n') 'x' else byte;
            return .footer_missing;
        },
        else => return null,
    }
}

fn mismatch(comptime what: []const u8, args: anytype) Error {
    std.debug.print("fuzz tz_rules: " ++ what ++ "\n", args);
    return error.Mismatch;
}

/// The day a change falls on, from its local midnight, against the rule: its month, its
/// weekday counted from 1970-01-01 (a Thursday), and its week, where week 5 is the last.
fn checkChangeDay(midnight: i64, year: i32, rule: posix.DateRule) Error!void {
    if (@mod(midnight, seconds_per_day) != 0) return mismatch("change at {d} is not at the rule's time", .{midnight});
    const days = @divExact(midnight, seconds_per_day);
    const date = civil.civilFromDays(days);
    if (date.year != year or date.month != rule.month) return mismatch("change in {d}-{d}, rule month {d} of {d}", .{ date.year, date.month, rule.month, year });
    if (@mod(days + 4, 7) != rule.weekday) return mismatch("change on weekday {d}, rule {d}", .{ @mod(days + 4, 7), rule.weekday });
    const last = @as(u32, date.day) + 7 > civil.monthLength(year, rule.month);
    const in_week = if (rule.week == 5) last else (date.day > (rule.week - 1) * 7 and date.day <= rule.week * 7);
    if (!in_week) return mismatch("change on day {d}, rule week {d}", .{ date.day, rule.week });
}

fn checkChanges(random: std.Random, rule: posix.Rule) Error!void {
    const dst = rule.dst orelse return;
    const year = random.intRangeAtMost(i32, civil.year_min, civil.year_max);
    const changes = posix.changesInYear(rule, year);
    if (changes[0].utoff != dst.utoff or !changes[0].is_dst) return mismatch("start change {any}", .{changes[0]});
    if (changes[1].utoff != rule.std_utoff or changes[1].is_dst) return mismatch("end change {any}", .{changes[1]});
    try checkChangeDay(changes[0].at + rule.std_utoff - dst.start.time, year, dst.start);
    try checkChangeDay(changes[1].at + dst.utoff - dst.end.time, year, dst.end);
}

fn checkDateRule(rule: posix.DateRule) Error!void {
    const time_limit: i64 = (rule_hours_max + 1) * 3600;
    if (rule.month < 1 or rule.month > 12 or rule.week < 1 or rule.week > 5 or rule.weekday > 6 or
        @abs(rule.time) >= time_limit) return mismatch("date rule out of bounds {any}", .{rule});
}

/// Bounds every accepted zone keeps, whatever bytes it came from.
fn checkInvariants(random: std.Random, zone: *const tzif.Zone) Error!void {
    if (zone.transition_count > transitions_max) return mismatch("transition count {d}", .{zone.transition_count});
    if (zone.type_count < 1 or zone.type_count > types_max) return mismatch("type count {d}", .{zone.type_count});
    var index: u32 = 0;
    while (index < zone.transition_count) : (index += 1) {
        const at = zone.transitions[index];
        if (at < civil.time_min or at > civil.time_max) return mismatch("transition {d} at {d}", .{ index, at });
        if (index > 0 and at <= zone.transitions[index - 1]) return mismatch("transition {d} out of order", .{index});
        if (zone.transition_types[index] >= zone.type_count) return mismatch("transition {d} type index", .{index});
    }
    index = 0;
    while (index < zone.type_count) : (index += 1) {
        const utoff = zone.types[index].utoff;
        if (utoff < tzif.utoff_min or utoff > tzif.utoff_max) return mismatch("type {d} offset {d}", .{ index, utoff });
    }
    const rule = zone.rule orelse return;
    const offset_limit: i32 = (offset_hours_max + 1) * 3600;
    if (@abs(rule.std_utoff) >= offset_limit) return mismatch("standard offset {d}", .{rule.std_utoff});
    const dst = rule.dst orelse return;
    // With no offset of its own, daylight time is an hour past standard time.
    if (@abs(dst.utoff) >= offset_limit + 3600) return mismatch("daylight offset {d}", .{dst.utoff});
    try checkDateRule(dst.start);
    try checkDateRule(dst.end);
    try checkChanges(random, rule);
}

/// An accepted file against its model, exactly.
fn checkAccepted(random: std.Random, model: *const Model, zone: *const tzif.Zone, counts: *Counts) Error!void {
    if (zone.transition_count != model.time_count) return mismatch("transition count {d}, model {d}", .{ zone.transition_count, model.time_count });
    if (zone.type_count != model.type_count) return mismatch("type count {d}, model {d}", .{ zone.type_count, model.type_count });
    const count = model.time_count;
    if (!std.mem.eql(i64, zone.transitions[0..count], model.transitions[0..count])) return mismatch("transitions differ", .{});
    if (!std.mem.eql(u8, zone.transition_types[0..count], model.transition_types[0..count])) return mismatch("transition types differ", .{});
    var index: u32 = 0;
    while (index < model.type_count) : (index += 1) {
        const expected: tzif.LocalType = .{ .utoff = model.utoffs[index], .is_dst = model.is_dst[index] == 1 };
        if (!std.meta.eql(zone.types[index], expected)) return mismatch("type {d} differs", .{index});
        if (expected.utoff == tzif.utoff_min) counts.utoff_min_taken += 1;
        if (expected.utoff == tzif.utoff_max) counts.utoff_max_taken += 1;
    }
    if (!std.meta.eql(zone.rule, model.rule)) return mismatch("rule {any}, model {any}", .{ zone.rule, model.rule });
    try checkInvariants(random, zone);
    if (count == transitions_max) counts.full_transitions += 1;
    if (model.type_count == types_max) counts.full_types += 1;
    if (model.char_count == chars_max) counts.full_chars += 1;
    if (count > 0 and model.transitions[0] == civil.time_min) counts.time_min_taken += 1;
    if (count > 0 and model.transitions[count - 1] == civil.time_max) counts.time_max_taken += 1;
}

/// The footer's text alone through `posix.parse`: the same rule, or the same error.
fn checkPosix(model: *const Model) Error!void {
    if (model.footer.len == 0) return;
    const actual: Outcome = if (posix.parse(model.footer.slice())) |rule| blk: {
        if (!std.meta.eql(@as(?posix.Rule, rule), model.rule)) return mismatch("posix rule {any}, model {any}", .{ rule, model.rule });
        break :blk acceptedOutcome(rule);
    } else |err| outcomeOf(err);
    if (actual != model.footer_outcome) {
        return mismatch("posix footer \"{s}\": {t}, model {t}", .{ model.footer.slice(), actual, model.footer_outcome });
    }
}

fn flipBytes(random: std.Random, bytes: []u8) void {
    assert(bytes.len > 0);
    const flips = random.intRangeAtMost(u32, 1, 3);
    var index: u32 = 0;
    while (index < flips) : (index += 1) bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8);
}

/// Changed bytes: any error, or a zone inside every bound.
fn checkChanged(random: std.Random, bytes: []const u8, counts: *Counts) Error!void {
    var zone: tzif.Zone = undefined;
    if (tzif.parse(bytes, &zone)) |_| {
        counts.flips_accepted += 1;
        try checkInvariants(random, &zone);
    } else |_| counts.flips_refused += 1;
}

/// One of the app's own zones: it parses and keeps every bound, and so does any changed
/// copy that is still accepted.
fn stepZone(random: std.Random, counts: *Counts) Error!void {
    const entry = zones.entries[random.uintLessThan(u32, zones.count)];
    var zone: tzif.Zone = undefined;
    tzif.parse(entry.bytes, &zone) catch |err| return mismatch("zone {s}: {t}", .{ entry.name, err });
    try checkInvariants(random, &zone);
    counts.zones += 1;
    if (entry.bytes.len > zone_copy_max) return mismatch("zone {s} is {d} bytes", .{ entry.name, entry.bytes.len });
    var copy: [zone_copy_max]u8 = undefined;
    @memcpy(copy[0..entry.bytes.len], entry.bytes);
    flipBytes(random, copy[0..entry.bytes.len]);
    try checkChanged(random, copy[0..entry.bytes.len], counts);
}

fn step(random: std.Random, model: *Model, file: *File, counts: *Counts) Error!void {
    const mode = random.uintLessThan(u8, 16);
    if (mode == 0) return stepZone(random, counts);
    const fault: FileFault = if (random.boolean()) .none else random.enumValue(FileFault);
    const times_min: u32 = switch (fault) {
        .transition_out_of_range, .type_index => 1,
        .transitions_unordered => 2,
        else => 0,
    };
    drawModel(random, model, times_min, if (fault == .type_abbreviation) chars_max - 1 else chars_max);
    drawFooter(random, model);
    try checkPosix(model);
    var expected = model.footer_outcome;
    if (applyModelFault(random, model, fault)) |outcome| expected = outcome;
    const footer_start = writeFile(random, model, file);
    if (applyByteFault(random, model, file, footer_start, fault)) |outcome| expected = outcome;
    if (mode == 1 and file.len > 0) {
        flipBytes(random, file.buffer[0..file.len]);
        return checkChanged(random, file.slice(), counts);
    }
    var zone: tzif.Zone = undefined;
    const actual: Outcome = if (tzif.parse(file.slice(), &zone)) |_| acceptedOutcome(zone.rule) else |err| outcomeOf(err);
    if (actual != expected) return mismatch("fault {t}: {t}, model {t}", .{ fault, actual, expected });
    counts.outcomes[@backingInt(actual)] += 1;
    if (@backingInt(actual) <= @backingInt(Outcome.accepted_dst)) try checkAccepted(random, model, &zone, counts);
}

fn reachedAll(counts: *const Counts) bool {
    for (counts.outcomes) |count| {
        if (count == 0) return false;
    }
    return counts.zones > 0 and counts.full_transitions > 0 and counts.full_types > 0 and
        counts.full_chars > 0 and counts.time_min_taken > 0 and counts.time_max_taken > 0 and
        counts.utoff_min_taken > 0 and counts.utoff_max_taken > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x7a1f_0c0d_7a1f_0c0d);
    const random = prng.random();
    var model: Model = undefined;
    var file: File = .{};
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &model, &file, &counts) catch |err| {
            std.debug.print("fuzz tz_rules: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz tz_rules: seed={d}", .{seed});
    for (std.enums.values(Outcome)) |outcome| {
        std.debug.print(" {t}={d}", .{ outcome, counts.outcomes[@backingInt(outcome)] });
    }
    std.debug.print(" zones={d} flips accepted={d} refused={d} full transitions={d} types={d} chars={d}\n", .{
        counts.zones, counts.flips_accepted, counts.flips_refused, counts.full_transitions, counts.full_types, counts.full_chars,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
