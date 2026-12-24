//! The setup checklist at the top of the account page (core 68).
//!
//! Job:
//!   Write what a pilot has set up and what they haven't, each item with a link to where
//!   it is done: the contact email (only when email is on), the timezone, the usual play
//!   times, a ticked feature, and for each ticked feature how many of the pilot's
//!   characters hold it, naming up to ten that don't and counting the rest. Nothing on the
//!   list is required, and the words say so.
//!
//! Inputs:
//!   A `Checklist` (src/users/setup.zig), already checked; names are escaped as text.
//!
//! Outputs:
//!   The section's markup, through the page's writer.
//!
//! Limits: `section_size_max`.

const std = @import("std");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const features = @import("../users/features.zig");
const setup = @import("../users/setup.zig");
const users = @import("../users/root.zig");

const Checklist = setup.Checklist;
const names_shown_max = setup.names_shown_max;

const section_start = html.markup(
    \\<h2>Setup</h2>
    \\<p>None of this is required: the list only shows what is set up and what isn't yet.</p>
    \\<ul>
    \\
);
const section_end = html.markup("</ul>\n");
const email_done = html.markup("<li>Done: your contact email is confirmed.</li>\n");
const email_missing = html.markup("<li>Not yet: <a href=\"#contact_address\">confirm a contact email</a>.</li>\n");
const timezone_done = html.markup("<li>Done: your timezone is set.</li>\n");
const timezone_missing = html.markup("<li>Not yet: <a href=\"#timezone\">set your timezone</a>.</li>\n");
const play_done = html.markup("<li>Done: when you usually play is set.</li>\n");
const play_missing = html.markup("<li>Not yet: <a href=\"#play\">say when you usually play</a>.</li>\n");
const ticked_done = html.markup("<li>Done: you ticked a feature for the app to read.</li>\n");
const ticked_missing = html.markup("<li>Not yet: <a href=\"/characters\">tick a feature</a> for the app to read.</li>\n");
const feature_done = html.markup("<li>Done: ");
const feature_missing = html.markup("<li>Not yet: ");
const feature_all = html.markup(": all ");
const feature_all_end = html.markup(" of your characters have it.</li>\n");
const feature_none = html.markup(": you have no characters to grant it to.</li>\n");
const feature_some = html.markup(": ");
const feature_of = html.markup(" of ");
const feature_grant = html.markup(" characters have it. <a href=\"/characters\">Grant it</a> to ");
const name_comma = html.markup(", ");
const more_start = html.markup(" and ");
const more_end = html.markup(" more");
const feature_end = html.markup(".</li>\n");

/// Each feature's name, as markup: the table's names are plain ASCII with nothing to escape
/// (features.zig checks them).
const feature_names: [features.all.len]html.Markup = names: {
    var names: [features.all.len]html.Markup = undefined;
    for (features.all, 0..) |feature, index| names[index] = html.markup(feature.name);
    break :names names;
};

/// Digits of a count at its longest: 256 characters.
const count_digits_max: u32 = 3;

/// The longest line for one feature: the lacking one, with every name escaped at its longest.
const feature_line_max: u32 = feature_missing.trusted_bytes.len + features.name_size_max +
    feature_some.trusted_bytes.len + 2 * count_digits_max + feature_of.trusted_bytes.len +
    feature_grant.trusted_bytes.len + names_shown_max * (users.name_size_max * html.render.escape_expansion_max) +
    (names_shown_max - 1) * name_comma.trusted_bytes.len + more_start.trusted_bytes.len + count_digits_max +
    more_end.trusted_bytes.len + feature_end.trusted_bytes.len;

/// The longest section: every fixed line at its longer form and every feature's line.
pub const section_size_max: u32 = section_start.trusted_bytes.len + email_missing.trusted_bytes.len +
    timezone_missing.trusted_bytes.len + play_missing.trusted_bytes.len + ticked_missing.trusted_bytes.len +
    features.all.len * feature_line_max + section_end.trusted_bytes.len;

comptime {
    // The longer form of each fixed line is the one the bound counts.
    assert(email_done.trusted_bytes.len <= email_missing.trusted_bytes.len);
    assert(timezone_done.trusted_bytes.len <= timezone_missing.trusted_bytes.len);
    assert(play_done.trusted_bytes.len <= play_missing.trusted_bytes.len);
    assert(ticked_done.trusted_bytes.len <= ticked_missing.trusted_bytes.len);
    // A done or name-less feature line is no longer than the lacking one.
    assert(feature_done.trusted_bytes.len + feature_all.trusted_bytes.len + count_digits_max +
        feature_all_end.trusted_bytes.len <= feature_line_max - features.name_size_max);
    assert(feature_missing.trusted_bytes.len + feature_none.trusted_bytes.len <= feature_line_max - features.name_size_max);
}

/// Writes the section from `checklist`; the email's line only when `email_on`.
pub fn render(writer: *html.Writer, checklist: *const Checklist, email_on: bool) html.render.Error!void {
    assert(checklist.ticked & ~features.known == 0);
    assert(checklist.done(email_on) <= checklist.total(email_on));
    try writer.raw(section_start);
    if (email_on) try line(writer, checklist.email_confirmed, email_done, email_missing);
    try line(writer, checklist.timezone_set, timezone_done, timezone_missing);
    try line(writer, checklist.play_set, play_done, play_missing);
    try line(writer, checklist.ticked != 0, ticked_done, ticked_missing);
    inline for (0..features.all.len) |index| {
        if (checklist.isTicked(index)) try renderFeature(writer, checklist, index, feature_names[index]);
    }
    try writer.raw(section_end);
}

/// A fixed item's line: `done` or `missing`.
fn line(writer: *html.Writer, is_done: bool, comptime done: html.Markup, comptime missing: html.Markup) html.render.Error!void {
    comptime assert(done.trusted_bytes.len <= missing.trusted_bytes.len);
    const before = writer.written().len;
    if (is_done) try writer.raw(done) else try writer.raw(missing);
    assert(writer.written().len > before);
}

/// One ticked feature's line: done when every character has it, else how many do and the
/// first of those that don't.
fn renderFeature(writer: *html.Writer, checklist: *const Checklist, index: usize, comptime name: html.Markup) html.render.Error!void {
    assert(checklist.isTicked(index));
    const count = &checklist.counts[index];
    assert(count.with + count.without == checklist.characters);
    var digits: [count_digits_max]u8 = undefined;
    if (checklist.featureDone(index)) {
        try writer.raw(feature_done);
        try writer.raw(name);
        try writer.raw(feature_all);
        try writer.text(std.fmt.bufPrint(&digits, "{d}", .{checklist.characters}) catch unreachable);
        return writer.raw(feature_all_end);
    }
    try writer.raw(feature_missing);
    try writer.raw(name);
    if (checklist.characters == 0) return writer.raw(feature_none);
    try writer.raw(feature_some);
    try writer.text(std.fmt.bufPrint(&digits, "{d}", .{count.with}) catch unreachable);
    try writer.raw(feature_of);
    try writer.text(std.fmt.bufPrint(&digits, "{d}", .{checklist.characters}) catch unreachable);
    try writer.raw(feature_grant);
    assert(count.shown > 0 and count.shown <= names_shown_max);
    for (count.names[0..count.shown], 0..) |*shown, at| {
        if (at > 0) try writer.raw(name_comma);
        try writer.text(shown.slice());
    }
    if (count.unnamed() > 0) {
        try writer.raw(more_start);
        try writer.text(std.fmt.bufPrint(&digits, "{d}", .{count.unnamed()}) catch unreachable);
        try writer.raw(more_end);
    }
    try writer.raw(feature_end);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn renderTest(buffer: *[section_size_max]u8, checklist: *const Checklist, email_on: bool) ![]const u8 {
    var writer: html.Writer = .init(buffer);
    try render(&writer, checklist, email_on);
    const written = writer.written();
    try testing.expect(std.mem.startsWith(u8, written, "<h2>Setup</h2>\n"));
    try testing.expect(std.mem.endsWith(u8, written, "</ul>\n"));
    return written;
}

fn testName(text: []const u8) setup.Name {
    var name: setup.Name = .{ .len = @intCast(text.len) };
    @memcpy(name.bytes[0..text.len], text);
    return name;
}

test "setup section: the email line only with email on, each item done or linked" {
    var buffer: [section_size_max]u8 = undefined;
    const none = try renderTest(&buffer, &.{}, true);
    try testing.expect(std.mem.find(u8, none, "<a href=\"#contact_address\">confirm a contact email</a>") != null);
    try testing.expect(std.mem.find(u8, none, "<a href=\"/characters\">tick a feature</a>") != null);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, none, "<li>Not yet: "));
    const off = try renderTest(&buffer, &.{ .email_confirmed = true }, false);
    try testing.expect(std.mem.find(u8, off, "contact email") == null);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, off, "<li>Not yet: "));
    const all: Checklist = .{ .email_confirmed = true, .timezone_set = true, .play_set = true };
    const done = try renderTest(&buffer, &all, true);
    // Only the feature is left: none is ticked.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, done, "Not yet"));
    try testing.expect(std.mem.find(u8, done, "<li>Not yet: <a href=\"/characters\">tick a feature</a>") != null);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, done, "<li>Done: "));
}

test "setup section: a ticked feature says how many have it, names ten escaped, counts the rest" {
    var buffer: [section_size_max]u8 = undefined;
    var list: Checklist = .{ .ticked = features.known, .characters = 3 };
    list.counts[0] = .{ .with = 3 };
    const held = try renderTest(&buffer, &list, false);
    try testing.expect(std.mem.find(u8, held, "<li>Done: My characters: all 3 of your characters have it.</li>") != null);
    list.characters = 0;
    list.counts[0] = .{};
    const nobody = try renderTest(&buffer, &list, false);
    try testing.expect(std.mem.find(u8, nobody, "<li>Not yet: My characters: you have no characters to grant it to.</li>") != null);
    list.characters = 14;
    list.counts[0] = .{ .with = 2, .without = 12, .shown = names_shown_max };
    for (&list.counts[0].names, 0..) |*name, index| name.* = testName(if (index == 0) "O'Neil" else "Bo");
    const lacking = try renderTest(&buffer, &list, false);
    try testing.expect(std.mem.find(u8, lacking, "<li>Not yet: My characters: 2 of 14 characters have it. " ++
        "<a href=\"/characters\">Grant it</a> to O&#39;Neil, Bo, ") != null);
    try testing.expectEqual(@as(usize, 9), std.mem.count(u8, lacking, "Bo"));
    try testing.expect(std.mem.endsWith(u8, lacking, ", Bo and 2 more.</li>\n</ul>\n"));
    // No more to count: the list ends at its last name.
    list.counts[0] = .{ .with = 0, .without = 1, .shown = 1 };
    list.characters = 1;
    list.counts[0].names[0] = testName("Cy");
    const one = try renderTest(&buffer, &list, false);
    try testing.expect(std.mem.endsWith(u8, one, "Grant it</a> to Cy.</li>\n</ul>\n"));
}
