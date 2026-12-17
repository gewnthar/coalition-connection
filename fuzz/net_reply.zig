//! Fuzz target for an outgoing exchange's HTTP reply (`cc.net.reply.parse`).
//!
//! Each iteration writes a whole reply from a drawn plan and a model that knows, from the
//! plan alone, what must come back: the status and body, or the one named error. The plan
//! draws a status line (HTTP/1.0 or 1.1, any code from 100 to 999, a reason or none),
//! filler headers with names in any case, spaces and tabs around values, sometimes one
//! of up to 1500 bytes, and a body framed by the close, a `Content-Length` or chunks
//! (leading zeros, either hex case, extensions, trailers, and a size line exactly as long
//! as the parser's window). At most one fault goes in:
//!
//!   - ReplyMalformed: a bad version, a code too short, too long, under 100 or with a
//!     non-digit, no blank line, a folded line, a line without a colon, an empty name, a
//!     space before the colon, or a length that isn't plain digits within u64;
//!   - ReplyUnsupported: a repeated length or coding, a coding other than chunked, a
//!     length beside chunked, or a content coding;
//!   - BodyMalformed: a length one over or under the body, or a chunk whose size runs
//!     past the bytes, misses its CRLF, holds a non-hex byte, overflows u64 or has a size
//!     line longer than the window; chunks cut before the last; bytes after the end; or a
//!     trailer line without a name.
//!
//! A reply that must be taken is then cut at every byte (one in sixteen), each cut with
//! its own named error or, framed by the close, the body cut to match; or one byte of it
//! changed, dropped or put in, which must be refused or give a body inside the bytes.
//!
//! The run fails with `error.LimitMissed` unless every fault, a reply taken under each
//! framing, the longest size line, the long header, a cut sweep and mutated replies taken
//! and refused all came up. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const reply = cc.net.reply;

pub const Error = error{ Mismatch, LimitMissed };

const buffer_size: u32 = 8192;
const chunks_max: u32 = 6;
const chunk_data_max: u32 = 48;
const body_max: u32 = 1024;
const fillers_max: u32 = 3;
const long_value_max: u32 = 1500;
/// The parser's window for one chunk-size line, CRLF included (`chunk_line_max` in reply.zig).
const chunk_line_max: u32 = 256;
/// A declared chunk size past any reply this target writes.
const size_past_end: u32 = buffer_size;

comptime {
    // A plan's worst case: the long header, three fillers, the framing headers, a body
    // at its largest or six chunks with one size line past the window, and trailers.
    assert(long_value_max + body_max + 1024 < buffer_size);
    assert(chunks_max * (chunk_line_max + 64 + chunk_data_max) < buffer_size);
}

const Fault = enum(u8) {
    none,
    status_version,
    status_short,
    status_long,
    status_low,
    status_digit,
    no_head_end,
    header_folded,
    header_no_colon,
    header_empty_name,
    header_space_name,
    length_text,
    length_repeated,
    coding_repeated,
    coding_other,
    length_and_chunked,
    content_encoding,
    length_over,
    length_under,
    chunk_past_end,
    chunk_no_crlf,
    chunk_digit,
    chunk_overflow,
    chunk_line_long,
    chunk_cut,
    chunk_after_end,
    trailer_no_colon,
};
const fault_count = @typeInfo(Fault).@"enum".field_names.len;

const Framing = enum(u8) { to_close, length, chunked };
const framing_count = @typeInfo(Framing).@"enum".field_names.len;

/// What one header line of the plan holds.
const Slot = enum(u8) {
    filler,
    long_filler,
    length,
    length_text,
    chunked,
    coding_other,
    encoding_other,
    encoding_identity,
    folded,
    no_colon,
    empty_name,
    space_name,
};
const slots_max: u32 = fillers_max + 5;

const Buf = struct {
    bytes: [buffer_size]u8 = undefined,
    len: u32 = 0,

    fn put(buf: *Buf, text: []const u8) void {
        assert(text.len <= buffer_size - buf.len);
        @memcpy(buf.bytes[buf.len..][0..text.len], text);
        buf.len += @intCast(text.len);
        assert(buf.len <= buffer_size);
    }

    fn slice(buf: *const Buf) []const u8 {
        assert(buf.len <= buffer_size);
        return buf.bytes[0..buf.len];
    }
};

const Case = struct {
    fault: Fault,
    framing: Framing,
    status: u16 = 0,
    /// The whole reply.
    out: Buf = .{},
    /// The body as framed on the wire.
    wire: Buf = .{},
    /// The body the parser must give back.
    body: Buf = .{},
    /// Bytes through the blank line.
    head_len: u32 = 0,
    line_256: bool = false,
    long_header: bool = false,
};

const Counts = struct {
    iterations: u32 = 0,
    faults: [fault_count]u32 = @splat(0),
    taken: [framing_count]u32 = @splat(0),
    line_256: u32 = 0,
    long_header: u32 = 0,
    sweeps: u32 = 0,
    mutated_taken: u32 = 0,
    mutated_refused: u32 = 0,
};

/// The error the model expects for `fault`; null when the reply must be taken.
fn faultError(fault: Fault) ?reply.Error {
    return switch (fault) {
        .none => null,
        .status_version, .status_short, .status_long, .status_low, .status_digit => error.ReplyMalformed,
        .no_head_end, .header_folded, .header_no_colon, .header_empty_name, .header_space_name => error.ReplyMalformed,
        .length_text => error.ReplyMalformed,
        .length_repeated, .coding_repeated, .coding_other, .length_and_chunked, .content_encoding => error.ReplyUnsupported,
        .length_over, .length_under => error.BodyMalformed,
        .chunk_past_end, .chunk_no_crlf, .chunk_digit, .chunk_overflow, .chunk_line_long => error.BodyMalformed,
        .chunk_cut, .chunk_after_end, .trailer_no_colon => error.BodyMalformed,
    };
}

/// The framing a fault needs, or a drawn one.
fn framingFor(random: std.Random, fault: Fault) Framing {
    return switch (fault) {
        .length_text, .length_repeated, .length_over, .length_under => .length,
        .coding_repeated, .length_and_chunked, .chunk_past_end, .chunk_no_crlf, .chunk_digit => .chunked,
        .chunk_overflow, .chunk_line_long, .chunk_cut, .chunk_after_end, .trailer_no_colon => .chunked,
        .coding_other => .to_close,
        else => random.enumValue(Framing),
    };
}

fn pick(random: std.Random, comptime options: []const []const u8) []const u8 {
    comptime assert(options.len > 0);
    const index = random.uintLessThan(u32, options.len);
    assert(index < options.len);
    return options[index];
}

/// `count` random bytes from `alphabet` into `out`.
fn putRandom(random: std.Random, out: *Buf, alphabet: []const u8, count: u32) void {
    assert(alphabet.len > 0);
    assert(count <= buffer_size - out.len);
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        out.put(&.{alphabet[random.uintLessThan(usize, alphabet.len)]});
    }
}

const printable = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~";
const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-";

fn writeStatus(random: std.Random, case: *Case) void {
    assert(case.out.len == 0);
    const out = &case.out;
    var digits: [3]u8 = undefined;
    case.status = random.intRangeAtMost(u16, 100, 999);
    _ = std.fmt.bufPrint(&digits, "{d}", .{case.status}) catch unreachable;
    switch (case.fault) {
        .status_version => out.put(pick(random, &.{ "HTTP/2 ", "HTTP/1.2 ", "HTTPS/1.1 ", "http/1.1 ", "HTTP/1.1\t", "HTTP/1.1  " })),
        .status_short => {
            out.put("HTTP/1.1 ");
            out.put(digits[0..2]);
            if (random.boolean()) out.put(" OK");
        },
        .status_long => {
            out.put("HTTP/1.1 ");
            out.put(&digits);
            out.put(pick(random, &.{ "0", "OK", "0 OK", "\tOK" }));
        },
        .status_low => {
            out.put("HTTP/1.1 0");
            putRandom(random, out, "0123456789", 2);
        },
        .status_digit => {
            digits[random.uintLessThan(u32, 3)] = pick(random, &.{ "x", "/", ":", " ", "-" })[0];
            out.put("HTTP/1.1 ");
            out.put(&digits);
        },
        else => {
            out.put(if (random.boolean()) "HTTP/1.1 " else "HTTP/1.0 ");
            out.put(&digits);
            if (random.boolean()) {
                out.put(" ");
                putRandom(random, out, printable, random.uintAtMost(u32, 24));
            }
        },
    }
    out.put("\r\n");
    assert(out.len > 2);
}

/// `name` in drawn letter case, the colon, drawn space, `value`, drawn space, CRLF.
fn writeHeader(random: std.Random, out: *Buf, name: []const u8, value: []const u8) void {
    assert(name.len > 0);
    const start = out.len;
    for (name) |byte| {
        out.put(&.{if (random.uintLessThan(u32, 4) == 0) std.ascii.toUpper(byte) else std.ascii.toLower(byte)});
    }
    out.put(":");
    putRandom(random, out, " \t", random.uintAtMost(u32, 2));
    out.put(value);
    putRandom(random, out, " \t", random.uintAtMost(u32, 2));
    out.put("\r\n");
    assert(out.len > start + name.len);
}

/// The `Content-Length` value: the wire body's length, one over or under it for those
/// faults, with up to two leading zeros.
fn lengthText(random: std.Random, case: *const Case, text: *[24]u8) []const u8 {
    assert(case.fault != .length_under or case.wire.len > 0);
    var length: u32 = case.wire.len;
    if (case.fault == .length_over) length += 1;
    if (case.fault == .length_under) length -= 1;
    const zeros = pick(random, &.{ "", "", "0", "00" });
    const written = std.fmt.bufPrint(text, "{s}{d}", .{ zeros, length }) catch unreachable;
    assert(written.len > 0);
    return written;
}

fn writeSlot(random: std.Random, case: *Case, slot: Slot) void {
    const out = &case.out;
    const start = out.len;
    var text: [24]u8 = undefined;
    switch (slot) {
        .filler => {
            var name: Buf = .{};
            name.put("X-");
            putRandom(random, &name, letters, random.intRangeAtMost(u32, 1, 10));
            var value: Buf = .{};
            putRandom(random, &value, printable, random.uintAtMost(u32, 40));
            writeHeader(random, out, name.slice(), value.slice());
        },
        .long_filler => {
            var value: Buf = .{};
            putRandom(random, &value, printable, random.intRangeAtMost(u32, 500, long_value_max));
            writeHeader(random, out, "X-Long", value.slice());
        },
        .length => writeHeader(random, out, "Content-Length", lengthText(random, case, &text)),
        .length_text => writeHeader(random, out, "Content-Length", pick(random, &.{
            "", "+1", "-1", "1_0", "0x5", "1 1", "18446744073709551616", "99999999999999999999",
        })),
        .chunked => writeHeader(random, out, "Transfer-Encoding", "chunked"),
        .coding_other => writeHeader(random, out, "Transfer-Encoding", pick(random, &.{
            "gzip", "gzip, chunked", "chunked, gzip", "identity", "chunkedx",
        })),
        .encoding_other => writeHeader(random, out, "Content-Encoding", pick(random, &.{ "gzip", "br", "deflate", "identity, gzip" })),
        .encoding_identity => writeHeader(random, out, "Content-Encoding", "identity"),
        .folded => out.put(pick(random, &.{ " folded\r\n", "\tfolded\r\n" })),
        .no_colon => out.put(pick(random, &.{ "NoColon\r\n", "X-A b\r\n" })),
        .empty_name => out.put(pick(random, &.{ ": v\r\n", ":\r\n" })),
        .space_name => out.put(pick(random, &.{ "X-A : v\r\n", "Transfer-Encoding\t: chunked\r\n" })),
    }
    assert(out.len > start);
}

/// The plan's header lines in a drawn order.
fn drawSlots(random: std.Random, case: *const Case, slots: *[slots_max]Slot) u32 {
    var count: u32 = 0;
    const fault = case.fault;
    const add = struct {
        fn add(list: *[slots_max]Slot, len: *u32, slot: Slot) void {
            assert(len.* < slots_max);
            list[len.*] = slot;
            len.* += 1;
        }
    }.add;
    const fillers = random.uintAtMost(u32, fillers_max);
    var index: u32 = 0;
    while (index < fillers) : (index += 1) add(slots, &count, .filler);
    if (random.uintLessThan(u32, 16) == 0) add(slots, &count, .long_filler);
    switch (case.framing) {
        .length => add(slots, &count, if (fault == .length_text) .length_text else .length),
        .chunked => add(slots, &count, .chunked),
        .to_close => {},
    }
    switch (fault) {
        .length_repeated => add(slots, &count, .length),
        .coding_repeated => add(slots, &count, .chunked),
        .length_and_chunked => add(slots, &count, .length),
        .coding_other => add(slots, &count, .coding_other),
        .content_encoding => add(slots, &count, .encoding_other),
        .header_folded => add(slots, &count, .folded),
        .header_no_colon => add(slots, &count, .no_colon),
        .header_empty_name => add(slots, &count, .empty_name),
        .header_space_name => add(slots, &count, .space_name),
        else => if (random.uintLessThan(u32, 8) == 0) add(slots, &count, .encoding_identity),
    }
    random.shuffle(Slot, slots[0..count]);
    assert(count <= slots_max);
    return count;
}

const SizeLine = enum { plain, window, past_window, digit, overflow };

/// One chunk-size line for `size`, shaped as `shape` says.
fn writeSizeLine(random: std.Random, wire: *Buf, size: u32, shape: SizeLine) void {
    const start = wire.len;
    var hex_buffer: [8]u8 = undefined;
    const hex = std.fmt.bufPrint(&hex_buffer, "{x}", .{size}) catch unreachable;
    for (hex) |*byte| {
        if (random.boolean()) byte.* = std.ascii.toUpper(byte.*);
    }
    switch (shape) {
        .plain => {
            putRandom(random, wire, "0", random.uintAtMost(u32, 3));
            wire.put(hex);
            if (random.uintLessThan(u32, 4) == 0) wire.put(pick(random, &.{ ";x", ";a=b", " ;ext=\"v\"", " " }));
        },
        .window, .past_window => {
            const line: u32 = if (shape == .window) chunk_line_max else random.intRangeAtMost(u32, chunk_line_max + 1, chunk_line_max + 40);
            putRandom(random, wire, "0", line - 2 - @as(u32, @intCast(hex.len)));
            wire.put(hex);
        },
        .digit => {
            const at = random.uintAtMost(usize, hex.len);
            wire.put(hex[0..at]);
            wire.put(pick(random, &.{ "g", "x", "-", "+", "_", "G" }));
            wire.put(hex[at..]);
        },
        .overflow => {
            wire.put("1");
            putRandom(random, wire, "0", random.intRangeAtMost(u32, 16, 20));
        },
    }
    wire.put("\r\n");
    assert(wire.len > start + 2);
    assert(shape != .window or wire.len - start == chunk_line_max);
}

/// The size line's shape for chunk `index` (the last chunk is index `count`).
fn sizeShape(case: *Case, index: u32, target: u32, window_at: ?u32) SizeLine {
    assert(target <= chunks_max);
    assert(index <= chunks_max);
    if (index == target) switch (case.fault) {
        .chunk_digit => return .digit,
        .chunk_overflow => return .overflow,
        .chunk_line_long => return .past_window,
        else => {},
    };
    if (window_at == index) {
        case.line_256 = true;
        return .window;
    }
    return .plain;
}

fn writeChunks(random: std.Random, case: *Case) void {
    assert(case.wire.len == 0);
    const fault = case.fault;
    const needs_data = fault == .chunk_no_crlf or fault == .chunk_past_end;
    const count: u32 = if (needs_data) random.intRangeAtMost(u32, 1, chunks_max) else random.uintAtMost(u32, chunks_max);
    // The chunk a size-line fault touches: a data chunk, or the last chunk (index `count`).
    const target: u32 = if (needs_data) random.uintLessThan(u32, count) else random.uintAtMost(u32, count);
    const window_at: ?u32 = if (fault == .none and random.uintLessThan(u32, 8) == 0) random.uintAtMost(u32, count) else null;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const data_len = random.intRangeAtMost(u32, if (needs_data) 2 else 1, chunk_data_max);
        var declared = data_len;
        if (index == target and fault == .chunk_no_crlf) declared = data_len - 1;
        if (index == target and fault == .chunk_past_end) declared = size_past_end;
        writeSizeLine(random, &case.wire, declared, sizeShape(case, index, target, window_at));
        const data_start = case.wire.len;
        assert(data_len + 2 <= buffer_size - data_start);
        case.wire.len += data_len;
        random.bytes(case.wire.bytes[data_start..case.wire.len]);
        case.body.put(case.wire.bytes[data_start..case.wire.len]);
        case.wire.put("\r\n");
    }
    if (fault == .chunk_cut) return;
    writeSizeLine(random, &case.wire, 0, sizeShape(case, count, target, window_at));
    writeTrailers(random, case);
    assert(case.wire.len > 0);
}

fn writeTrailers(random: std.Random, case: *Case) void {
    const start = case.wire.len;
    const trailers = random.uintAtMost(u32, 2);
    const bad_at: ?u32 = if (case.fault == .trailer_no_colon) random.uintAtMost(u32, trailers) else null;
    var index: u32 = 0;
    while (index <= trailers) : (index += 1) {
        if (bad_at == index) case.wire.put(pick(random, &.{ "NoColon\r\n", ": v\r\n", "X-T v\r\n" }));
        if (index < trailers) writeHeader(random, &case.wire, "X-Trailer", "1");
    }
    case.wire.put("\r\n");
    if (case.fault == .chunk_after_end) case.wire.put(pick(random, &.{ "x", "\r\n", "0\r\n\r\n" }));
    assert(case.wire.len >= start + 2);
}

/// Writes the plan into `case.out`, and the body the model expects into `case.body`.
fn build(random: std.Random, case: *Case) void {
    assert(case.out.len == 0 and case.wire.len == 0);
    switch (case.framing) {
        .chunked => writeChunks(random, case),
        .to_close, .length => {
            const big = random.uintLessThan(u32, 16) == 0;
            const low: u32 = if (case.fault == .length_under) 1 else 0;
            const len = random.intRangeAtMost(u32, low, if (big) body_max else 64);
            case.wire.len = len;
            random.bytes(case.wire.bytes[0..len]);
            case.body.put(case.wire.slice());
        },
    }
    writeStatus(random, case);
    var slots: [slots_max]Slot = undefined;
    const count = drawSlots(random, case, &slots);
    for (slots[0..count]) |slot| {
        if (slot == .long_filler) case.long_header = true;
        writeSlot(random, case, slot);
    }
    if (case.fault == .no_head_end) return;
    case.out.put("\r\n");
    case.head_len = case.out.len;
    case.out.put(case.wire.slice());
    assert(case.out.len == case.head_len + case.wire.len);
}

/// Parses `text` from a copy, since a chunked body is decoded in place.
fn parseCopy(scratch: *Buf, text: []const u8) reply.Error!reply.Reply {
    assert(text.len <= buffer_size);
    @memcpy(scratch.bytes[0..text.len], text);
    scratch.len = @intCast(text.len);
    return reply.parse(scratch.bytes[0..text.len]);
}

/// The parse of a whole reply against the model.
fn checkWhole(case: *const Case, scratch: *Buf) Error!void {
    assert(case.out.len > 0);
    const result = parseCopy(scratch, case.out.slice());
    if (faultError(case.fault)) |want| {
        if (result) |_| return error.Mismatch else |err| if (err != want) return error.Mismatch;
        return;
    }
    assert(case.head_len > 0);
    const parsed = result catch return error.Mismatch;
    if (parsed.status != case.status) return error.Mismatch;
    if (!std.mem.eql(u8, parsed.body, case.body.slice())) return error.Mismatch;
}

/// Every cut of a reply that must be taken: no blank line yet is ReplyMalformed; after it,
/// a body framed by the close comes back cut too, any other is BodyMalformed.
fn checkCuts(case: *const Case, scratch: *Buf) Error!void {
    assert(case.fault == .none);
    assert(case.head_len > 0 and case.head_len <= case.out.len);
    var cut: u32 = 0;
    while (cut < case.out.len) : (cut += 1) {
        const result = parseCopy(scratch, case.out.bytes[0..cut]);
        if (cut < case.head_len) {
            if (result) |_| return error.Mismatch else |err| if (err != error.ReplyMalformed) return error.Mismatch;
        } else if (case.framing == .to_close) {
            const parsed = result catch return error.Mismatch;
            if (!std.mem.eql(u8, parsed.body, case.wire.bytes[0 .. cut - case.head_len])) return error.Mismatch;
        } else {
            if (result) |_| return error.Mismatch else |err| if (err != error.BodyMalformed) return error.Mismatch;
        }
    }
}

/// One byte changed, dropped or put in: refused, or a body inside the bytes.
fn checkMutated(random: std.Random, case: *const Case, scratch: *Buf, counts: *Counts) Error!void {
    assert(case.out.len > 0 and case.out.len < buffer_size);
    var text: Buf = .{};
    text.put(case.out.slice());
    const at = random.uintLessThan(u32, text.len);
    switch (random.uintLessThan(u32, 3)) {
        0 => text.bytes[at] = random.int(u8),
        1 => {
            std.mem.copyForwards(u8, text.bytes[at .. text.len - 1], text.bytes[at + 1 .. text.len]);
            text.len -= 1;
        },
        else => {
            std.mem.copyBackwards(u8, text.bytes[at + 1 .. text.len + 1], text.bytes[at..text.len]);
            text.bytes[at] = random.int(u8);
            text.len += 1;
        },
    }
    const parsed = parseCopy(scratch, text.slice()) catch {
        counts.mutated_refused += 1;
        return;
    };
    if (parsed.status < 100 or parsed.status > 999) return error.Mismatch;
    if (parsed.body.len > text.len) return error.Mismatch;
    counts.mutated_taken += 1;
}

fn step(random: std.Random, counts: *Counts, scratch: *Buf) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    const fault: Fault = if (random.uintLessThan(u32, 3) == 0) .none else random.enumValue(Fault);
    var case: Case = .{ .fault = fault, .framing = framingFor(random, fault) };
    build(random, &case);
    try checkWhole(&case, scratch);
    counts.faults[@backingInt(fault)] += 1;
    if (fault != .none) return;
    counts.taken[@backingInt(case.framing)] += 1;
    if (case.line_256) counts.line_256 += 1;
    if (case.long_header) counts.long_header += 1;
    if (random.uintLessThan(u32, 16) == 0) {
        try checkCuts(&case, scratch);
        counts.sweeps += 1;
    }
    if (random.uintLessThan(u32, 4) == 0) try checkMutated(random, &case, scratch, counts);
    assert(case.head_len > 0);
}

fn reachedAll(counts: *const Counts) bool {
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    for (counts.faults) |seen| if (seen == 0) return false;
    for (counts.taken) |seen| if (seen == 0) return false;
    return counts.line_256 > 0 and counts.long_header > 0 and counts.sweeps > 0 and
        counts.mutated_taken > 0 and counts.mutated_refused > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x4e37_4e37_7e91_7e91);
    const random = prng.random();
    var counts: Counts = .{};
    var scratch: Buf = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts, &scratch) catch |err| {
            std.debug.print("fuzz net_reply: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz net_reply: seed={d} taken close={d} length={d} chunked={d} line 256={d} long header={d} sweeps={d} mutated taken={d} refused={d}\n", .{
        seed,               counts.taken[0], counts.taken[1],      counts.taken[2],        counts.line_256,
        counts.long_header, counts.sweeps,   counts.mutated_taken, counts.mutated_refused,
    });
    if (!reachedAll(&counts)) {
        for (counts.faults, 0..) |seen, index| {
            if (seen == 0) std.debug.print("fuzz net_reply: fault {s} never came up\n", .{@tagName(@as(Fault, @fromBackingInt(@intCast(index))))});
        }
        return error.LimitMissed;
    }
}
