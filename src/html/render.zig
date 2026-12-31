//! HTML rendering (roadmap core 31): pages written into fixed buffers, escaped by default.
//!
//! Job:
//!   Write a page into a buffer the caller owns, without allocating. Text and attribute
//!   values are escaped on the way in, so a name that came from EVE can't open a tag or leave
//!   an attribute. Markup goes out unescaped only through `Writer.raw`, which takes a
//!   `Markup` known at compile time: runtime data has no path to the page without escaping.
//!
//! Inputs:
//!   `Writer.init`: the buffer to fill, at most 4 GiB.
//!   `Writer.raw`: trusted markup, made by `markup` from a compile-time string.
//!   `Writer.text`: text for an element's content.
//!   `Writer.attribute`: an attribute's name (compile time) and value (any UTF-8).
//!
//! Outputs:
//!   `Writer.written`: the page so far. Every write is whole or not at all: on BufferFull or
//!   InvalidUtf8 the writer is left as it was, so a caller can stop or write something
//!   shorter in its place.
//!
//! Contexts: the writer knows whether the page stands in text or inside an open tag. `text`
//! goes only in text and `attribute` only inside a tag; anything else is a bug and stops on
//! an assertion. `markup` works out at compile time where its string leaves the page from
//! either place, and refuses a string that would leave it anywhere escaping can't cover:
//! inside a quoted or unquoted attribute value, a comment, or a script or style element.
//!
//! Escaping: & < > " and ' become &amp; &lt; &gt; &quot; and &#39; in text and attribute
//! values alike. Attribute values are always written double-quoted, and only names on a
//! short list (plus aria-* and data-*) are taken: none of them runs script, loads a URL or
//! changes how the page is drawn. An attribute that needs a URL goes in as markup with a
//! constant value until a slice needs a checked one. Text that isn't valid UTF-8 is refused
//! rather than passed on for the browser to guess at.
//!
//! Limits: the buffer's own length; no constants of its own.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;

/// Where the page stands between writes.
pub const Context = enum(u8) {
    /// In an element's content: `text` and markup may follow.
    text,
    /// Inside an open tag, outside any value: `attribute` and markup may follow.
    tag,
};

/// Markup written as it is. Made by `markup`; `Writer.raw` takes only one known at compile
/// time.
pub const Markup = struct {
    trusted_bytes: []const u8,
    /// Where the markup leaves the page when written in text, or null if it may not be.
    after_text: ?Context,
    /// Where it leaves the page when written inside a tag, or null if it may not be.
    after_tag: ?Context,
};

pub const Error = error{
    /// The write doesn't fit what is left of the buffer. Nothing was written.
    BufferFull,
    /// The text or value isn't valid UTF-8. Nothing was written.
    InvalidUtf8,
};

/// The longest an escaped byte becomes ("&quot;").
pub const escape_expansion_max: u32 = 6;

/// Longest attribute name taken.
const attribute_name_size_max: u32 = 32;

/// Attribute names taken besides aria-* and data-*: none runs script, loads a URL or
/// styles the page.
const attribute_names_allowed = [_][]const u8{
    "class", "id", "title", "alt", "lang", "dir", "role", "value", "max", "placeholder", "for",
};

/// What each byte is written as: its entity, or an empty string when written as it is.
const entities: [256][]const u8 = table: {
    var table: [256][]const u8 = @splat("");
    table['&'] = "&amp;";
    table['<'] = "&lt;";
    table['>'] = "&gt;";
    table['"'] = "&quot;";
    table['\''] = "&#39;";
    break :table table;
};

comptime {
    @setEvalBranchQuota(2_000);
    var longest: u32 = 0;
    for (entities) |replacement| longest = @max(longest, replacement.len);
    assert(longest == escape_expansion_max);
    for (attribute_names_allowed) |name| assert(attributeNameAllowed(name));
}

/// Trusted markup from a compile-time string: tags, constant attributes, a doctype.
pub fn markup(comptime bytes: []const u8) Markup {
    comptime {
        @setEvalBranchQuota(1000 + 200 * bytes.len);
        if (bytes.len == 0) @compileError("markup: empty");
        if (!std.unicode.utf8ValidateSlice(bytes)) @compileError("markup: not UTF-8");
        const value: Markup = .{
            .trusted_bytes = bytes,
            .after_text = contextAfter(bytes, .text),
            .after_tag = contextAfter(bytes, .tag),
        };
        if (value.after_text == null and value.after_tag == null) {
            @compileError("markup: leaves the page where escaping can't cover: " ++ bytes);
        }
        return value;
    }
}

/// States `contextAfter` passes through.
const Scan = enum { text, tag, tag_equals, quoted_double, quoted_single, comment, raw_text };

/// Where `bytes`, written from `start`, leaves the page: in text, inside a tag, or null when
/// it ends anywhere else (in a value, a comment, a script or style element) or gives an
/// attribute an unquoted value.
pub fn contextAfter(bytes: []const u8, start: Context) ?Context {
    var state: Scan = if (start == .text) .text else .tag;
    // A script or style tag that is open, whose content runs until its closing tag.
    var raw_name: ?[]const u8 = null;
    var at: usize = 0;
    while (at < bytes.len) {
        const rest = bytes[at..];
        const byte = bytes[at];
        at += 1;
        switch (state) {
            .text => if (std.mem.startsWith(u8, rest, "<!--")) {
                state = .comment;
                at += 3;
            } else if (byte == '<') {
                state = .tag;
                raw_name = rawTextName(rest[1..]);
            },
            .tag => switch (byte) {
                '>' => state = if (raw_name == null) .text else .raw_text,
                '=' => state = .tag_equals,
                '"', '\'' => return null,
                else => {},
            },
            .tag_equals => switch (byte) {
                ' ', '\t', '\n' => {},
                '"' => state = .quoted_double,
                '\'' => state = .quoted_single,
                else => return null,
            },
            .quoted_double => if (byte == '"') {
                state = .tag;
            },
            .quoted_single => if (byte == '\'') {
                state = .tag;
            },
            .comment => if (std.mem.startsWith(u8, rest, "-->")) {
                state = .text;
                at += 2;
            },
            .raw_text => if (closesRawText(rest, raw_name.?)) {
                state = .tag;
                at += 1 + raw_name.?.len;
                raw_name = null;
            },
        }
    }
    // Comments and closing tags skip their marker whole; nothing reads past the end.
    assert(at >= bytes.len);
    assert(state != .raw_text or raw_name != null);
    if (raw_name != null) return null;
    return switch (state) {
        .text => .text,
        .tag => .tag,
        else => null,
    };
}

/// "script" or "style" when `name` (the bytes after a '<') opens one, in any case.
fn rawTextName(name: []const u8) ?[]const u8 {
    const names = [_][]const u8{ "script", "style" };
    for (names) |candidate| {
        if (!std.ascii.startsWithIgnoreCase(name, candidate)) continue;
        if (name.len == candidate.len) return candidate;
        const next = name[candidate.len];
        if (!std.ascii.isAlphanumeric(next) and next != '-') return candidate;
    }
    return null;
}

/// Whether `rest` starts with the closing tag of the `name` element, in any case.
fn closesRawText(rest: []const u8, name: []const u8) bool {
    assert(name.len > 0);
    assert(rest.len > 0);
    return std.mem.startsWith(u8, rest, "</") and std.ascii.startsWithIgnoreCase(rest[2..], name);
}

/// Whether `Writer.attribute` takes `name`: one on the allowed list, or aria- or data-
/// followed by lowercase letters, digits and hyphens, at most 32 bytes in all.
pub fn attributeNameAllowed(name: []const u8) bool {
    if (name.len == 0 or name.len > attribute_name_size_max) return false;
    var allowed = false;
    for (attribute_names_allowed) |candidate| {
        if (std.mem.eql(u8, name, candidate)) allowed = true;
    }
    for ([_][]const u8{ "aria-", "data-" }) |prefix| {
        if (name.len > prefix.len and std.mem.startsWith(u8, name, prefix)) {
            allowed = true;
            for (name[prefix.len..]) |byte| {
                const lower = byte >= 'a' and byte <= 'z';
                const digit = byte >= '0' and byte <= '9';
                if (!lower and !digit and byte != '-') allowed = false;
            }
        }
    }
    // Whatever the list says, nothing taken may start an event handler or end the name.
    assert(!allowed or !std.mem.startsWith(u8, name, "on"));
    assert(!allowed or std.mem.findAny(u8, name, " =\"'<>/") == null);
    return allowed;
}

/// The length of `value` once escaped.
pub fn escapedLength(value: []const u8) u64 {
    var length: u64 = 0;
    for (value) |byte| {
        const replacement = entities[byte];
        length += if (replacement.len == 0) 1 else replacement.len;
    }
    assert(length >= value.len);
    assert(length <= @as(u64, value.len) * escape_expansion_max);
    return length;
}

pub const Writer = struct {
    buffer: []u8,
    len: u32,
    context: Context,

    pub fn init(buffer: []u8) Writer {
        assert(buffer.len > 0);
        assert(buffer.len <= std.math.maxInt(u32));
        return .{ .buffer = buffer, .len = 0, .context = .text };
    }

    /// The page written so far.
    pub fn written(self: *const Writer) []const u8 {
        assert(self.buffer.len <= std.math.maxInt(u32));
        assert(self.len <= self.buffer.len);
        return self.buffer[0..self.len];
    }

    /// Writes trusted markup as it is. The markup must be one that may follow the page's
    /// context (see `contextAfter`).
    pub fn raw(self: *Writer, comptime value: Markup) Error!void {
        const next = switch (self.context) {
            .text => value.after_text,
            .tag => value.after_tag,
        };
        assert(next != null);
        const start = self.len;
        try self.reserve(value.trusted_bytes.len);
        @memcpy(self.buffer[start..][0..value.trusted_bytes.len], value.trusted_bytes);
        self.len = start + @as(u32, @intCast(value.trusted_bytes.len));
        self.context = next.?;
        assert(self.len <= self.buffer.len);
    }

    /// Writes `value`, escaped, as an element's text.
    pub fn text(self: *Writer, value: []const u8) Error!void {
        assert(self.context == .text);
        if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
        const start = self.len;
        const length = escapedLength(value);
        try self.reserve(length);
        self.len = start + escapeInto(self.buffer[start..], value);
        assert(self.len - start == length);
        assert(self.len <= self.buffer.len);
    }

    /// Writes ` name="value"` inside an open tag, the value escaped. `name` must pass
    /// `attributeNameAllowed`.
    pub fn attribute(self: *Writer, comptime name: []const u8, value: []const u8) Error!void {
        comptime assert(attributeNameAllowed(name));
        assert(self.context == .tag);
        if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
        const prefix = " " ++ name ++ "=\"";
        const prefix_len: u32 = prefix.len;
        const start = self.len;
        const length = prefix_len + escapedLength(value) + 1;
        try self.reserve(length);
        @memcpy(self.buffer[start..][0..prefix_len], prefix);
        var at: u32 = start + prefix_len;
        at += escapeInto(self.buffer[at..], value);
        self.buffer[at] = '"';
        self.len = at + 1;
        assert(self.len - start == length);
        assert(self.len <= self.buffer.len);
    }

    /// Opens a link to one of the site's own paths with a number after it,
    /// `<a href="/path/123">`, from text. The path is the code's own, checked when it
    /// compiles, and digits mean the same in a value as anywhere, so nothing needs escaping.
    pub fn numberedLink(self: *Writer, comptime prefix: []const u8, number: u64) Error!void {
        comptime {
            assert(prefix.len >= 2 and prefix[0] == '/' and prefix[prefix.len - 1] == '/');
            for (prefix) |byte| assert(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '/' or byte == '-');
        }
        assert(self.context == .text);
        var digits: [20]u8 = undefined;
        const number_text = fits.print(&digits, "{d}", .{number});
        const head = "<a href=\"" ++ prefix;
        const length = head.len + number_text.len + 2;
        const start = self.len;
        try self.reserve(length);
        @memcpy(self.buffer[start..][0..head.len], head);
        @memcpy(self.buffer[start + head.len ..][0..number_text.len], number_text);
        @memcpy(self.buffer[start + head.len + number_text.len ..][0..2], "\">");
        self.len = start + @as(u32, @intCast(length));
        assert(self.context == .text and self.len <= self.buffer.len);
    }

    /// Opens a form that asks with GET for one of the site's own paths with a number after
    /// it, `<form method="get" action="/path/123">`, from text: safe as `numberedLink` is.
    pub fn numberedForm(self: *Writer, comptime prefix: []const u8, number: u64) Error!void {
        comptime {
            assert(prefix.len >= 2 and prefix[0] == '/' and prefix[prefix.len - 1] == '/');
            for (prefix) |byte| assert(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '/' or byte == '-');
        }
        assert(self.context == .text);
        var digits: [20]u8 = undefined;
        const number_text = fits.print(&digits, "{d}", .{number});
        const head = "<form method=\"get\" action=\"" ++ prefix;
        const length = head.len + number_text.len + 2;
        const start = self.len;
        try self.reserve(length);
        @memcpy(self.buffer[start..][0..head.len], head);
        @memcpy(self.buffer[start + head.len ..][0..number_text.len], number_text);
        @memcpy(self.buffer[start + head.len + number_text.len ..][0..2], "\">");
        self.len = start + @as(u32, @intCast(length));
        assert(self.context == .text and self.len <= self.buffer.len);
    }

    /// Opens a link to one of the site's own paths with a query the code built,
    /// `<a href="/path?a=1&amp;b=x">`, from text. The path is checked when it compiles; the
    /// query may hold only lowercase letters, digits, `=`, `&`, `_` and `-`, so it can name
    /// no other site or scheme and end no attribute, and each `&` is written escaped.
    pub fn queryLink(self: *Writer, comptime path: []const u8, query: []const u8) Error!void {
        comptime {
            assert(path.len >= 2 and path[0] == '/' and path[1] != '/');
            for (path) |byte| assert(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '/' or byte == '-');
        }
        assert(self.context == .text);
        assert(query.len <= std.math.maxInt(u16));
        var ampersands: u32 = 0;
        for (query) |byte| {
            assert(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '=' or byte == '&' or byte == '_' or byte == '-');
            ampersands += @intFromBool(byte == '&');
        }
        const head = "<a href=\"" ++ path ++ "?";
        const start = self.len;
        try self.reserve(head.len + query.len + 4 * ampersands + 2);
        @memcpy(self.buffer[start..][0..head.len], head);
        var at: u32 = start + @as(u32, head.len);
        for (query) |byte| {
            const piece: []const u8 = if (byte == '&') "&amp;" else &.{byte};
            @memcpy(self.buffer[at..][0..piece.len], piece);
            at += @intCast(piece.len);
        }
        @memcpy(self.buffer[at..][0..2], "\">");
        self.len = at + 2;
        assert(self.len - start == head.len + query.len + 4 * ampersands + 2);
        assert(self.context == .text and self.len <= self.buffer.len);
    }

    /// Checks that `length` more bytes fit; writes nothing.
    fn reserve(self: *const Writer, length: u64) Error!void {
        assert(self.len <= self.buffer.len);
        assert(self.buffer.len <= std.math.maxInt(u32));
        if (length > self.buffer.len - self.len) return error.BufferFull;
    }
};

/// Writes `value` escaped at the start of `destination` and returns the bytes written. The
/// caller has reserved room, so the count fits in u32 like the buffer it lands in.
fn escapeInto(destination: []u8, value: []const u8) u32 {
    assert(destination.len <= std.math.maxInt(u32));
    assert(escapedLength(value) <= destination.len);
    var at: u32 = 0;
    for (value) |byte| {
        const replacement = entities[byte];
        if (replacement.len == 0) {
            destination[at] = byte;
            at += 1;
        } else {
            @memcpy(destination[at..][0..replacement.len], replacement);
            at += @intCast(replacement.len);
        }
    }
    assert(at >= value.len);
    return at;
}

const testing = std.testing;

test "html: text escapes the five characters and keeps the rest" {
    var buffer: [128]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writer.text("a&b<c>d\"e'f Ünïcødé 漢字");
    try testing.expectEqualStrings("a&amp;b&lt;c&gt;d&quot;e&#39;f Ünïcødé 漢字", writer.written());
    try writer.text("");
    try testing.expectEqual(@as(usize, 49), writer.written().len);
}

test "html: a character name can't open a tag or leave an attribute" {
    var buffer: [256]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writer.raw(markup("<p"));
    try writer.attribute("title", "\" onmouseover=\"alert(1)");
    try writer.raw(markup(">"));
    try writer.text("</p><script>alert(1)</script>");
    try writer.raw(markup("</p>"));
    try testing.expectEqualStrings(
        "<p title=\"&quot; onmouseover=&quot;alert(1)\">" ++
            "&lt;/p&gt;&lt;script&gt;alert(1)&lt;/script&gt;</p>",
        writer.written(),
    );
}

test "html: a write fits exactly, and one byte short leaves the page unchanged" {
    var buffer: [16]u8 = undefined;
    var writer: Writer = .init(buffer[0..13]);
    try writer.raw(markup("<b>"));
    try testing.expectError(error.BufferFull, writer.text("a&b<"));
    try testing.expectEqualStrings("<b>", writer.written());
    try writer.text("a&b<"[0..3]);
    try testing.expectEqualStrings("<b>a&amp;b", writer.written());
    try testing.expectError(error.BufferFull, writer.raw(markup("</b>")));
    try testing.expectEqual(Context.text, writer.context);
    try writer.raw(markup("</"));
    try writer.raw(markup("b"));
    try testing.expectError(error.BufferFull, writer.raw(markup(">")));
    try testing.expectEqual(@as(u32, 13), writer.len);
    try testing.expectEqual(Context.tag, writer.context);
    try testing.expectEqualStrings("<b>a&amp;b</b", writer.written());

    var attribute_buffer: [13]u8 = undefined;
    var attributes: Writer = .init(&attribute_buffer);
    try attributes.raw(markup("<i"));
    try testing.expectError(error.BufferFull, attributes.attribute("id", "a&b"));
    try testing.expectEqual(@as(u32, 2), attributes.len);
    try attributes.attribute("id", "a<");
    try testing.expectEqualStrings("<i id=\"a&lt;\"", attributes.written());
}

test "html: text and values that aren't UTF-8 are refused, nothing written" {
    var buffer: [64]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writer.text("ok");
    var tag_buffer: [64]u8 = undefined;
    var tag: Writer = .init(&tag_buffer);
    try tag.raw(markup("<p"));
    const invalid = [_][]const u8{ "\xff", "a\xc3", "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80" };
    for (invalid) |value| {
        try testing.expectError(error.InvalidUtf8, writer.text(value));
        try testing.expectError(error.InvalidUtf8, tag.attribute("class", value));
    }
    try testing.expectEqualStrings("ok", writer.written());
    try testing.expectEqualStrings("<p", tag.written());
}

test "html: a query link escapes each ampersand and leaves the page in text" {
    var buffer: [64]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writer.queryLink("/planets/plan", "p=12&n=3&have=gas");
    try writer.text("x");
    try std.testing.expectEqualStrings("<a href=\"/planets/plan?p=12&amp;n=3&amp;have=gas\">x", writer.written());
    var small: [24]u8 = undefined;
    var full: Writer = .init(&small);
    try std.testing.expectError(error.BufferFull, full.queryLink("/planets/plan", "p=12&n=3"));
    try std.testing.expectEqual(@as(u32, 0), full.len);
}

test "html: a numbered link opens in text and leaves the page in text" {
    var buffer: [64]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writer.numberedLink("/my-characters/", 90000001);
    try writer.text("Ann");
    try writer.raw(markup("</a>"));
    try std.testing.expectEqualStrings("<a href=\"/my-characters/90000001\">Ann</a>", writer.written());
    var small: [20]u8 = undefined;
    var full: Writer = .init(&small);
    try std.testing.expectError(error.BufferFull, full.numberedLink("/my-characters/", 1));
    try std.testing.expectEqual(@as(usize, 0), full.written().len);
}

test "html: only listed attribute names are taken" {
    const allowed = [_][]const u8{
        "id", "class", "title", "alt", "lang", "aria-label", "data-id", "data-aaaaaaaaaaaaaaaaaaaaaaaaaaa",
    };
    for (allowed) |name| try testing.expect(attributeNameAllowed(name));
    const refused = [_][]const u8{
        "",       "onclick",  "onload",  "style",   "href", "src",                               "srcdoc", "action",
        "name",   "target",   "values",  "Class",   "ID",   "data",                              "data-",  "aria-",
        "data-A", "data-a b", "data-a=", "aria-\"", "x",    "data-aaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    };
    for (refused) |name| try testing.expect(!attributeNameAllowed(name));
}

test "html: markup may leave the page only in text or inside a tag" {
    const cases = [_]struct { bytes: []const u8, start: Context, after: ?Context }{
        .{ .bytes = "<!doctype html><p>", .start = .text, .after = .text },
        .{ .bytes = "<p", .start = .text, .after = .tag },
        .{ .bytes = "<p class=\"x\" lang='en'", .start = .text, .after = .tag },
        .{ .bytes = ">", .start = .tag, .after = .text },
        .{ .bytes = "<a href=\"", .start = .text, .after = null },
        .{ .bytes = "<a href='", .start = .text, .after = null },
        .{ .bytes = "<a href=", .start = .text, .after = null },
        .{ .bytes = "<a href=x>", .start = .text, .after = null },
        .{ .bytes = " onclick=\"", .start = .tag, .after = null },
        .{ .bytes = "<!-- a", .start = .text, .after = null },
        .{ .bytes = "<!-- a -->", .start = .text, .after = .text },
        .{ .bytes = "<script>", .start = .text, .after = null },
        .{ .bytes = "<SCRIPT src=\"/a.js\">", .start = .text, .after = null },
        .{ .bytes = "<style>p{}</style>", .start = .text, .after = .text },
        .{ .bytes = "<script src=\"/a.js\"></ScRiPt>", .start = .text, .after = .text },
        .{ .bytes = "<script", .start = .text, .after = null },
        .{ .bytes = "<scripts>", .start = .text, .after = .text },
        .{ .bytes = "<p \"", .start = .text, .after = null },
    };
    for (cases) |case| {
        try testing.expectEqual(case.after, contextAfter(case.bytes, case.start));
    }
    const closing = comptime markup("</p>");
    try testing.expectEqual(@as(?Context, .text), closing.after_text);
    try testing.expectEqual(@as(?Context, .text), closing.after_tag);
}

test "html: escapedLength agrees with what is written" {
    const values = [_][]const u8{ "", "plain", "&&&&", "\"'<>&", "Ünï", "<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<" };
    for (values) |value| {
        var buffer: [512]u8 = undefined;
        var writer: Writer = .init(&buffer);
        try writer.text(value);
        try testing.expectEqual(escapedLength(value), writer.len);
    }
    try testing.expectEqual(@as(u64, 160), escapedLength("<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<"));
    try testing.expectEqual(@as(u64, 6 * 3), escapedLength("\"\"\""));
}
