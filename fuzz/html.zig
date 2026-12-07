//! Fuzz target for the HTML escaper (`cc.html.render`).
//!
//! Each iteration draws a value from an alphabet of the five escaped characters, plain
//! ASCII, multi-byte UTF-8 and bytes that break UTF-8, then writes it as text or as an
//! attribute into a writer that already holds a drawn prefix, in a buffer of exactly the
//! size needed, one byte short, or a drawn size. A model with its own entity table says
//! what must come back: InvalidUtf8 or BufferFull with the prefix untouched, or the prefix
//! followed by the model's escaped bytes. Every page written must also hold no bare < > "
//! or ' from the value, and decode back to the value.
//!
//! The run fails with `error.LimitMissed` unless it reached text and attributes written,
//! both errors, every escaped character and an exact fit. Every loop is bounded; a failing
//! seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const render = cc.html.render;

pub const Error = error{ Mismatch, LimitMissed };

/// Most pieces drawn into one value, and the most bytes a value or a page holds here.
const pieces_max: u32 = 24;
const value_size_max: u32 = 4 * pieces_max + 1;
/// What the writer holds before the value: text ends in content, attributes inside a tag.
const text_prefix = "<p class=\"x\">";
const tag_prefix = "<p class=\"x\"";
const page_size_max: u32 = text_prefix.len + " title=\"".len + value_size_max * render.escape_expansion_max + 1;

/// What a value is drawn from: one piece per draw.
const pieces = [_][]const u8{
    "&",   "<",    ">",    "\"",           "'",                "a",        "Z",            "0",
    " ",   "=",    ";",    "#",            "\n",               "\xc3\xa9", "\xe6\xbc\xa2", "\xf0\x9f\x9a\x80",
    "&lt", "\xff", "\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xc0\xaf",
};
/// The pieces before this index are whole UTF-8 sequences; each piece after it holds a byte
/// that no neighbour can make valid (a stray continuation, an overlong form, a surrogate,
/// past U+10FFFF, 0xff), since every piece before it ends a whole sequence. So a value is
/// valid exactly when it holds none of them and doesn't end in the cut lead byte.
const pieces_valid: u32 = 17;
/// The model's own table, in the order of `escaped`.
const escaped = "&<>\"'";
/// A lead byte with its continuation missing, drawn only at a value's end.
const cut_lead = "\xc3";
const entities = [_][]const u8{ "&amp;", "&lt;", "&gt;", "&quot;", "&#39;" };

comptime {
    assert(escaped.len == entities.len);
    for (pieces) |piece| assert(piece.len <= 4);
    assert(tag_prefix.len < text_prefix.len);
    assert(pieces.len - pieces_valid == 5);
}

const Counts = struct {
    iterations: u32 = 0,
    text_written: u32 = 0,
    attributes_written: u32 = 0,
    invalid: u32 = 0,
    full: u32 = 0,
    exact: u32 = 0,
    characters: [escaped.len]u32 = @splat(0),
};

const Draw = struct {
    value: [value_size_max]u8 = undefined,
    value_len: u32 = 0,
    /// Whether the value is valid UTF-8, known from how it was drawn.
    valid: bool = true,
    expected: [page_size_max]u8 = undefined,
    expected_len: u32 = 0,
};

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x47_7a1e_5ca9_e0f1);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz html: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz html: seed={d} text={d} attributes={d} invalid={d} full={d} exact={d}\n", .{
        seed, counts.text_written, counts.attributes_written, counts.invalid, counts.full, counts.exact,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}

fn reachedAll(counts: *const Counts) bool {
    assert(counts.iterations > 0);
    for (counts.characters) |count| if (count == 0) return false;
    const reached = counts.text_written > 0 and counts.attributes_written > 0 and
        counts.invalid > 0 and counts.full > 0 and counts.exact > 0;
    assert(counts.text_written + counts.attributes_written + counts.invalid + counts.full <= counts.iterations);
    return reached;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    var draw: Draw = .{};
    drawValue(random, &draw);
    const as_attribute = random.boolean();
    const prefix = if (as_attribute) tag_prefix else text_prefix;
    const valid = draw.valid;
    // The drawn validity and the standard library's must agree before either is trusted.
    if (valid != std.unicode.utf8ValidateSlice(draw.value[0..draw.value_len])) return error.Mismatch;
    modelPage(&draw, prefix, as_attribute);

    var buffer: [page_size_max]u8 = undefined;
    const prefix_len: u32 = @intCast(prefix.len);
    const size: u32 = switch (random.uintLessThan(u32, 3)) {
        0 => draw.expected_len,
        1 => @max(prefix_len, draw.expected_len -| 1),
        else => random.intRangeAtMost(u32, prefix_len, page_size_max),
    };
    var writer: render.Writer = .init(buffer[0..size]);
    if (as_attribute) {
        writer.raw(render.markup(tag_prefix)) catch return error.Mismatch;
    } else {
        writer.raw(render.markup(text_prefix)) catch return error.Mismatch;
    }
    const value = draw.value[0..draw.value_len];
    const result = if (as_attribute) writer.attribute("title", value) else writer.text(value);
    result catch |err| {
        const expected_error: render.Error = if (!valid) error.InvalidUtf8 else error.BufferFull;
        if (err != expected_error) return error.Mismatch;
        if (valid and size >= draw.expected_len) return error.Mismatch;
        if (!std.mem.eql(u8, writer.written(), prefix)) return error.Mismatch;
        if (err == error.InvalidUtf8) counts.invalid += 1 else counts.full += 1;
        return;
    };
    if (!valid or size < draw.expected_len) return error.Mismatch;
    if (!std.mem.eql(u8, writer.written(), draw.expected[0..draw.expected_len])) return error.Mismatch;
    if (size == draw.expected_len) counts.exact += 1;
    if (as_attribute) counts.attributes_written += 1 else counts.text_written += 1;
    try checkDecodes(writer.written()[prefix.len..], value, as_attribute, counts);
}

fn drawValue(random: std.Random, draw: *Draw) void {
    const count = random.uintAtMost(u32, pieces_max);
    // Most values stay valid UTF-8, so the written path is reached often.
    const valid_only = random.uintLessThan(u32, 4) != 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const choices: u32 = if (valid_only) pieces_valid else pieces.len;
        const choice = random.uintLessThan(u32, choices);
        const piece = pieces[choice];
        @memcpy(draw.value[draw.value_len..][0..piece.len], piece);
        draw.value_len += @intCast(piece.len);
        if (choice >= pieces_valid) draw.valid = false;
    }
    if (!valid_only and random.uintLessThan(u32, 4) == 0) {
        draw.value[draw.value_len] = cut_lead[0];
        draw.value_len += 1;
        draw.valid = false;
    }
    assert(draw.value_len <= value_size_max);
    assert(!valid_only or draw.valid);
}

/// The page the model expects: the prefix, then the value escaped by the model's own table,
/// wrapped in ` title="…"` when written as an attribute.
fn modelPage(draw: *Draw, prefix: []const u8, as_attribute: bool) void {
    append(draw, prefix);
    if (as_attribute) append(draw, " title=\"");
    for (draw.value[0..draw.value_len]) |byte| {
        if (std.mem.findScalar(u8, escaped, byte)) |index| {
            append(draw, entities[index]);
        } else {
            append(draw, &.{byte});
        }
    }
    if (as_attribute) append(draw, "\"");
    assert(draw.expected_len >= prefix.len + draw.value_len);
    assert(draw.expected_len <= page_size_max);
}

fn append(draw: *Draw, bytes: []const u8) void {
    assert(draw.expected_len + bytes.len <= page_size_max);
    @memcpy(draw.expected[draw.expected_len..][0..bytes.len], bytes);
    draw.expected_len += @intCast(bytes.len);
    assert(draw.expected_len <= page_size_max);
}

/// The written bytes hold no bare escaped character, and decode back to `value`.
fn checkDecodes(written: []const u8, value: []const u8, as_attribute: bool, counts: *Counts) Error!void {
    assert(written.len >= value.len);
    const body = if (as_attribute) written[" title=\"".len .. written.len - 1] else written;
    var decoded: [value_size_max]u8 = undefined;
    var decoded_len: u32 = 0;
    var at: u32 = 0;
    while (at < body.len) {
        assert(decoded_len < value_size_max);
        if (body[at] == '&') {
            const index = entityAt(body[at..]) orelse return error.Mismatch;
            decoded[decoded_len] = escaped[index];
            counts.characters[index] += 1;
            at += @intCast(entities[index].len);
        } else {
            if (std.mem.findScalar(u8, escaped, body[at]) != null) return error.Mismatch;
            decoded[decoded_len] = body[at];
            at += 1;
        }
        decoded_len += 1;
    }
    if (!std.mem.eql(u8, decoded[0..decoded_len], value)) return error.Mismatch;
    assert(at == body.len);
}

fn entityAt(bytes: []const u8) ?u32 {
    assert(bytes.len > 0);
    assert(bytes[0] == '&');
    for (entities, 0..) |name, index| {
        if (std.mem.startsWith(u8, bytes, name)) return @intCast(index);
    }
    return null;
}
