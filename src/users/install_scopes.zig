//! The install guide's list of scopes (docs/install.md), checked against the code.
//!
//! Job:
//!   The guide tells an installer which scopes to tick in the EVE developer application,
//!   each with the feature it is for. A scope left unticked makes the login of anyone who
//!   chooses its feature fail, so the list must be exactly src/sso/scopes.zig's, in bit
//!   order, each row naming the features (src/users/features.zig) that read with it.
//!
//! Inputs:
//!   The guide's text, embedded at build time (build.zig's `install_guide`).
//!
//! Outputs:
//!   Nothing, or a named error saying how the list differs.
//!
//! Limits: a guide of at most `guide_size_max` bytes; the list is read row by row, at most
//! one row more than there are scopes.

const std = @import("std");
const assert = std.debug.assert;
const scopes = @import("../sso/scopes.zig");
const features = @import("features.zig");

pub const begin_marker = "<!-- scopes: begin -->\n";
pub const end_marker = "<!-- scopes: end -->";
pub const header = "| Scope | Feature |\n| --- | --- |\n";
pub const guide_size_max: u32 = 256 * 1024;

pub const Error = error{
    GuideTooLarge,
    MarkersMissing,
    HeaderMissing,
    RowMalformed,
    RowMissing,
    RowExtra,
    ScopeWrong,
    FeatureWrong,
};

/// Whether the guide's list holds every scope, in bit order, each with its features.
pub fn check(guide: []const u8) Error!void {
    assert(scopes.all.len > 0);
    assert(features.all.len > 0);
    if (guide.len > guide_size_max) return error.GuideTooLarge;
    const begin = std.mem.find(u8, guide, begin_marker) orelse return error.MarkersMissing;
    const after_begin = guide[begin + begin_marker.len ..];
    const end = std.mem.find(u8, after_begin, end_marker) orelse return error.MarkersMissing;
    const list = after_begin[0..end];
    if (!std.mem.startsWith(u8, list, header)) return error.HeaderMissing;
    var rows = std.mem.splitScalar(u8, list[header.len..], '\n');
    var index: u32 = 0;
    // Bounded: one row per scope, then one more to catch an extra row.
    while (index <= scopes.all.len) : (index += 1) {
        const line = rows.next() orelse break;
        if (line.len == 0) {
            // Only the end marker's own line may follow the last row.
            if (rows.peek() != null) return error.RowMalformed;
            break;
        }
        if (index == scopes.all.len) return error.RowExtra;
        try checkRow(line, &scopes.all[index]);
    }
    if (index < scopes.all.len) return error.RowMissing;
    assert(index == scopes.all.len);
}

/// One row: "| `<scope>` | <features> |", for `scope`.
fn checkRow(line: []const u8, scope: *const scopes.Scope) Error!void {
    assert(line.len > 0);
    assert(scope.name.len > 0);
    const open = "| `";
    const middle = "` | ";
    const close = " |";
    if (!std.mem.startsWith(u8, line, open) or !std.mem.endsWith(u8, line, close)) return error.RowMalformed;
    const inner = line[open.len .. line.len - close.len];
    const split = std.mem.find(u8, inner, middle) orelse return error.RowMalformed;
    if (!std.mem.eql(u8, inner[0..split], scope.name)) return error.ScopeWrong;
    if (!featuresMatch(inner[split + middle.len ..], @as(scopes.Mask, 1) << scope.bit)) return error.FeatureWrong;
}

/// Whether `cell` names exactly the features that read with `bit`, in feature order,
/// separated by ", ".
fn featuresMatch(cell: []const u8, bit: scopes.Mask) bool {
    assert(@popCount(bit) == 1);
    assert(bit & scopes.known == bit);
    var rest = cell;
    var named: u32 = 0;
    for (features.all) |feature| {
        if (feature.scopes & bit == 0) continue;
        if (named > 0) {
            if (!std.mem.startsWith(u8, rest, ", ")) return false;
            rest = rest[2..];
        }
        if (!std.mem.startsWith(u8, rest, feature.name)) return false;
        rest = rest[feature.name.len..];
        named += 1;
    }
    // Every known scope is read by some feature, so a row never names none.
    return named > 0 and rest.len == 0;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const guide_text = @embedFile("install_guide");

test "install guide: its list of scopes is the code's, each with its features" {
    try check(guide_text);
}

/// The guide with `old` (which must occur once) replaced by `new`, in `buffer`.
fn edited(buffer: []u8, old: []const u8, new: []const u8) []const u8 {
    const at = std.mem.find(u8, guide_text, old).?;
    assert(std.mem.find(u8, guide_text[at + 1 ..], old) == null);
    const size = guide_text.len - old.len + new.len;
    assert(size <= buffer.len);
    @memcpy(buffer[0..at], guide_text[0..at]);
    @memcpy(buffer[at..][0..new.len], new);
    @memcpy(buffer[at + new.len ..][0 .. guide_text.len - at - old.len], guide_text[at + old.len ..]);
    return buffer[0..size];
}

test "install guide: a list that differs from the code is refused, naming how" {
    var buffer: [guide_size_max]u8 = undefined;
    const last = "| `esi-activities.read_character.v1` | Mercenary dens |\n";
    try testing.expectError(error.RowMissing, check(edited(&buffer, last, "")));
    try testing.expectError(error.RowExtra, check(edited(&buffer, last, last ++ "| `esi-x.v1` | Planets |\n")));
    try testing.expectError(error.ScopeWrong, check(edited(&buffer, "`esi-skills.read_skills.v1`", "`esi-skills.read_skills.v2`")));
    try testing.expectError(error.FeatureWrong, check(edited(&buffer, "| `esi-planets.manage_planets.v1` | Planets |", "| `esi-planets.manage_planets.v1` | Contracts |")));
    try testing.expectError(error.FeatureWrong, check(edited(&buffer, "| `esi-planets.manage_planets.v1` | Planets |", "| `esi-planets.manage_planets.v1` | Planets, Contracts |")));
    try testing.expectError(error.RowMalformed, check(edited(&buffer, "| `esi-planets.manage_planets.v1` | Planets |", "| esi-planets.manage_planets.v1 | Planets |")));
    try testing.expectError(error.MarkersMissing, check(edited(&buffer, end_marker, "<!-- end -->")));
    try testing.expectError(error.HeaderMissing, check(edited(&buffer, "| Scope | Feature |", "| Scope | For |")));
    // Two rows swapped: out of bit order, so the first is the wrong scope.
    const swapped = "| `esi-skills.read_skillqueue.v1` | My characters |\n| `esi-skills.read_skills.v1` | My characters |\n";
    try testing.expectError(error.ScopeWrong, check(edited(&buffer, "| `esi-skills.read_skills.v1` | My characters |\n| `esi-skills.read_skillqueue.v1` | My characters |\n", swapped)));
    // A blank line inside the list, before its last row.
    try testing.expectError(error.RowMalformed, check(edited(&buffer, "| `esi-location.read_online.v1` |", "\n| `esi-location.read_online.v1` |")));
}

test "install guide: a row names exactly the features that read with its scope" {
    // The features that read with bit 0 are exactly "My characters".
    try testing.expect(featuresMatch("My characters", 1));
    try testing.expect(!featuresMatch("My characters, Planets", 1));
    try testing.expect(!featuresMatch("", 1));
    try testing.expect(!featuresMatch("My characters ", 1));
}

test "install guide: a guide larger than the limit is refused" {
    var big: [guide_size_max + 1]u8 = undefined;
    @memset(&big, ' ');
    try testing.expectError(error.GuideTooLarge, check(&big));
}
