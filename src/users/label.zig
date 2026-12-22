//! Account labels (roadmap core 36): the name a user gives the EVE account a character is
//! on, such as "Account 3", since EVE doesn't tell apps which characters share one.
//!
//! Job:
//!   Decide what a label may hold and turn the characters page's form value into one. A
//!   label is valid UTF-8 of at most `code_points_max` code points and `size_max` bytes,
//!   with its outer spaces trimmed. Control characters (C0, DEL and C1), the line and
//!   paragraph separators, and the bidirectional formatting characters (the marks,
//!   embeddings, overrides and isolates) are refused, so a label can't break a line or
//!   reorder the text around it. Labels are compared byte for byte, so the same text in
//!   composed and decomposed forms makes two labels. A label
//!   that is empty once trimmed clears the character's label.
//!
//! Inputs:
//!   A form value as a browser encodes it (`fromForm`), or a label read back from Postgres
//!   (`decodeStored`); both untrusted, so every check is a named error.
//!
//! Outputs:
//!   A `Label`: its bytes, trimmed and checked; a length of 0 means no label.
//!
//! Limits (src/constants.zig):
//!   character_label_size_max, character_label_code_points_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

pub const size_max: u32 = constants.character_label_size_max;
pub const code_points_max: u32 = constants.character_label_code_points_max;
/// Bytes of a form value once decoded, before its spaces are trimmed. Reason: a label at
/// its longest with as many spaces again around it; a longer value is refused.
pub const form_decoded_size_max: u32 = 2 * size_max;

comptime {
    // A label's length fits the u8 that keeps it, and every code point fits its bytes.
    assert(size_max <= std.math.maxInt(u8));
    assert(code_points_max * 4 <= size_max);
}

pub const Error = error{
    /// The label isn't valid UTF-8.
    LabelNotUtf8,
    /// More than `size_max` bytes or `code_points_max` code points once trimmed.
    LabelTooLong,
    /// A control or bidirectional formatting character.
    LabelCharacterRefused,
};

pub const FormError = Error || error{
    /// A `%` not followed by two hex digits.
    LabelEscapeInvalid,
};

pub const Label = struct {
    bytes: [size_max]u8 = undefined,
    len: u8 = 0,

    /// The label's text; empty when there is none.
    pub fn slice(label: *const Label) []const u8 {
        assert(label.len <= size_max);
        assert(label.len == 0 or label.bytes[0] != ' ');
        return label.bytes[0..label.len];
    }

    pub fn eql(a: *const Label, b: *const Label) bool {
        assert(a.len <= size_max);
        assert(b.len <= size_max);
        return std.mem.eql(u8, a.slice(), b.slice());
    }
};

/// The label `text` names: its outer spaces trimmed, then checked. Empty when it names
/// none.
pub fn parse(text: []const u8) Error!Label {
    if (!std.unicode.utf8ValidateSlice(text)) return error.LabelNotUtf8;
    const trimmed = std.mem.trim(u8, text, " ");
    if (trimmed.len > size_max) return error.LabelTooLong;
    var view = std.unicode.Utf8View.initUnchecked(trimmed).iterator();
    var count: u32 = 0;
    while (view.nextCodepoint()) |code_point| : (count += 1) {
        assert(count < trimmed.len); // Each code point takes at least one byte.
        if (count == code_points_max) return error.LabelTooLong;
        if (refused(code_point)) return error.LabelCharacterRefused;
    }
    var label: Label = .{ .len = @intCast(trimmed.len) };
    @memcpy(label.bytes[0..trimmed.len], trimmed);
    assert(count <= code_points_max);
    assert(std.mem.eql(u8, label.slice(), trimmed));
    return label;
}

/// Whether a label refuses `code_point`: a control character, a line or paragraph
/// separator, or a bidirectional mark, embedding, override or isolate. `code_point` is a
/// Unicode scalar value, as a valid UTF-8 decoding gives.
pub fn refused(code_point: u21) bool {
    assert(code_point <= 0x10ffff);
    assert(code_point < 0xd800 or code_point > 0xdfff);
    const control = code_point < 0x20 or (code_point >= 0x7f and code_point <= 0x9f);
    const mark = code_point == 0x061c or code_point == 0x200e or code_point == 0x200f;
    const separator = code_point == 0x2028 or code_point == 0x2029;
    const embedding = code_point >= 0x202a and code_point <= 0x202e;
    const isolate = code_point >= 0x2066 and code_point <= 0x2069;
    return control or mark or separator or embedding or isolate;
}

/// The label a characters page's form sent, as a browser encodes it
/// (application/x-www-form-urlencoded: `+` for a space, `%XX` for any other byte).
pub fn fromForm(encoded: []const u8) FormError!Label {
    assert(encoded.len <= constants.http_request_size_max);
    var decoded: [form_decoded_size_max]u8 = undefined;
    var len: u32 = 0;
    var at: u32 = 0;
    while (at < encoded.len) : (len += 1) {
        assert(len <= at);
        if (len == decoded.len) return error.LabelTooLong;
        const byte = encoded[at];
        if (byte == '%') {
            if (encoded.len - at < 3) return error.LabelEscapeInvalid;
            const high = std.fmt.charToDigit(encoded[at + 1], 16) catch return error.LabelEscapeInvalid;
            const low = std.fmt.charToDigit(encoded[at + 2], 16) catch return error.LabelEscapeInvalid;
            decoded[len] = high * 16 + low;
            at += 3;
        } else {
            decoded[len] = if (byte == '+') ' ' else byte;
            at += 1;
        }
    }
    const label = try parse(decoded[0..len]);
    assert(label.len <= len);
    return label;
}

/// A label read back from Postgres: null for none, or else one `parse` would keep as it
/// is (non-empty, already trimmed). Anything else is `LabelInvalid`.
pub fn decodeStored(field: ?[]const u8) error{LabelInvalid}!?Label {
    const text = field orelse return null;
    if (text.len == 0 or text.len > size_max) return error.LabelInvalid;
    const label = parse(text) catch return error.LabelInvalid;
    if (label.len != text.len) return error.LabelInvalid;
    assert(std.mem.eql(u8, label.slice(), text));
    assert(label.bytes[label.len - 1] != ' ');
    return label;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// `count` copies of `unit`, for tests.
fn repeat(comptime unit: []const u8, comptime count: u32) []const u8 {
    comptime assert(count > 0);
    comptime assert(unit.len > 0);
    const result = comptime filled: {
        var bytes: [unit.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(bytes[index * unit.len ..][0..unit.len], unit);
        break :filled bytes;
    };
    return &result;
}

test "label: outer spaces go, and an empty label clears" {
    try testing.expectEqualStrings("Account 3", (try parse("  Account 3 ")).slice());
    try testing.expectEqualStrings("a  b", (try parse("a  b")).slice());
    for ([_][]const u8{ "", " ", "    " }) |text| try testing.expectEqual(@as(u8, 0), (try parse(text)).len);
}

test "label: 32 code points and 128 bytes, and no further" {
    try testing.expectEqual(@as(u8, 32), (try parse(repeat("a", 32))).len);
    try testing.expectError(error.LabelTooLong, parse(repeat("a", 33)));
    // Four-byte code points: 32 of them fill the 128 bytes.
    try testing.expectEqual(@as(u8, 128), (try parse(repeat("\u{1F680}", 32))).len);
    try testing.expectError(error.LabelTooLong, parse(repeat("\u{1F680}", 33)));
    // Two-byte code points: 33 of them fit the bytes but not the count.
    try testing.expectError(error.LabelTooLong, parse(repeat("\u{00E9}", 33)));
    // Spaces outside the limit are trimmed before it is checked.
    try testing.expectEqual(@as(u8, 32), (try parse(comptime "   " ++ repeat("a", 32) ++ "   ")).len);
    try testing.expectEqualStrings("Ålesund 星", (try parse("Ålesund 星")).slice());
}

test "label: control and bidirectional formatting characters are refused" {
    const refused_texts = [_][]const u8{
        "a\x00b",     "a\tb",       "a\nb",       "a\x1fb",     "a\x7fb",
        "a\u{0080}b", "a\u{009F}b", "a\u{061C}b", "a\u{200E}b", "a\u{200F}b",
        "a\u{202A}b", "a\u{202E}b", "a\u{2066}b", "a\u{2069}b",
    };
    for (refused_texts) |text| try testing.expectError(error.LabelCharacterRefused, parse(text));
    // Each refused range's neighbours on both sides are taken.
    const refused_points = [_]u21{
        0x00,   0x1f,   0x7f,   0x80,   0x9f, 0x061c, 0x200e, 0x200f, 0x2028, 0x2029,
        0x202a, 0x202e, 0x2066, 0x2069,
    };
    for (refused_points) |code_point| try testing.expect(refused(code_point));
    const taken_points = [_]u21{
        0x20, 0x7e, 0xa0, 0x061b, 0x061d, 0x200d, 0x2010, 0x2027, 0x202f, 0x2065, 0x206a,
    };
    for (taken_points) |code_point| try testing.expect(!refused(code_point));
    for ([_][]const u8{ "a\u{00A0}b", "a\u{2065}b", "a\u{202F}b", "a\u{2027}b", "~" }) |text| {
        _ = try parse(text);
    }
    try testing.expectError(error.LabelCharacterRefused, parse("a\u{2029}b"));
}

test "label: text that isn't UTF-8 is refused" {
    for ([_][]const u8{ "\xff", "a\xc3", "\xed\xa0\x80", "\xc0\xaf" }) |text| {
        try testing.expectError(error.LabelNotUtf8, parse(text));
    }
}

test "label: a form value is decoded, then trimmed and checked" {
    try testing.expectEqualStrings("Account 3", (try fromForm("Account+3")).slice());
    try testing.expectEqualStrings("A&B=C+", (try fromForm("A%26B%3dC%2B")).slice());
    try testing.expectEqualStrings("Ålesund", (try fromForm("%C3%85lesund")).slice());
    try testing.expectEqual(@as(u8, 0), (try fromForm("")).len);
    try testing.expectEqual(@as(u8, 0), (try fromForm("+%20+")).len);
    for ([_][]const u8{ "%", "a%2", "%zz", "%+1", "%-1", "a%g0" }) |text| {
        try testing.expectError(error.LabelEscapeInvalid, fromForm(text));
    }
    try testing.expectError(error.LabelNotUtf8, fromForm("%C3"));
    try testing.expectError(error.LabelCharacterRefused, fromForm("a%0Ab"));
    try testing.expectError(error.LabelCharacterRefused, fromForm("%E2%80%AE"));
    // Up to twice a label's bytes may arrive, spaces and all; past that is refused.
    try testing.expectEqual(@as(u8, 32), (try fromForm(comptime repeat("+", 224) ++ repeat("a", 32))).len);
    try testing.expectError(error.LabelTooLong, fromForm(comptime repeat("+", 225) ++ repeat("a", 32)));
}

test "label: a label read back must be one the app would store" {
    try testing.expectEqual(@as(?Label, null), try decodeStored(null));
    try testing.expectEqualStrings("Account 3", (try decodeStored("Account 3")).?.slice());
    const invalid = [_][]const u8{ "", " Account", "Account ", "a\nb", "\xff", repeat("a", 33), repeat("a", 129) };
    for (invalid) |text| try testing.expectError(error.LabelInvalid, decodeStored(text));
}
