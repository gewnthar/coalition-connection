//! The reader of the static data's index (roadmap core 70): latest/'s redirect, then the
//! release's own index.
//!
//! Job:
//!   https://sde.evetech.net/tranquility/latest/ redirects to the current release, whose
//!   index names the release and holds one object with a member for every table, under the
//!   table's name: its links, and a version that changes only when the table does. This
//!   reads the release and, for each table the app loads (src/sde/tables.zig), its version
//!   and the path of its JSON Lines file.
//!
//! Every path the app follows is checked here: it must lie under /tranquility/ on
//! sde.evetech.net, as an absolute URL on that host, an absolute path, or a path relative
//! to the index's own, and hold only letters, digits and . _ - /, with no empty or dot
//! segment. A table's address redirects once more, to its file, which may lie under
//! /blobs/ too. Nothing else is ever requested.
//!
//! Inputs:
//!   The index's text and a Location header: untrusted.
//!
//! Outputs:
//!   An `Index`, with each table found or not, or a named error.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("../sso/json.zig");
const tables = @import("tables.zig");

pub const token_size_max = constants.sde_token_size_max;
pub const path_size_max = constants.sde_path_size_max;
pub const host = "sde.evetech.net";
pub const root = "/tranquility/";
pub const latest_path = root ++ "latest/";
/// Where a table's address redirects: CCP names each file by a hash of what it holds.
pub const files_root = "/blobs/";

pub const Error = error{
    /// Not a JSON object of the expected shape, or not UTF-8.
    Syntax,
    /// The release is missing, empty, too long or holds a byte outside printable ASCII.
    ReleaseInvalid,
    /// A table this app loads has a bad version or a path outside /tranquility/.
    TableInvalid,
    /// A table is listed twice.
    TableRepeated,
};

pub const PathError = error{
    /// Not under /tranquility/ (or, for a table's file, /blobs/) on the same host, too
    /// long, or with a forbidden byte or segment.
    PathInvalid,
};

/// A bounded piece of text: a release, a version or an ETag.
pub const Token = struct {
    bytes: [token_size_max]u8 = undefined,
    len: u32 = 0,

    pub fn slice(token: *const Token) []const u8 {
        assert(token.len <= token_size_max);
        assert(token.len == 0 or token.bytes[0] > ' ');
        return token.bytes[0..token.len];
    }

    pub fn eql(a: *const Token, b: *const Token) bool {
        assert(a.len <= token_size_max);
        assert(b.len <= token_size_max);
        return std.mem.eql(u8, a.slice(), b.slice());
    }

    /// Copies `text` in, or refuses it: empty, too long, or outside printable ASCII.
    pub fn set(token: *Token, text: []const u8) error{Invalid}!void {
        assert(token.len <= token_size_max);
        if (text.len == 0 or text.len > token_size_max) return error.Invalid;
        for (text) |byte| if (byte <= ' ' or byte >= 0x7f) return error.Invalid;
        @memcpy(token.bytes[0..text.len], text);
        token.len = @intCast(text.len);
        assert(token.len > 0);
    }
};

pub const Path = struct {
    bytes: [path_size_max]u8 = undefined,
    len: u32 = 0,

    pub fn slice(path: *const Path) []const u8 {
        assert(path.len <= path_size_max);
        assert(path.len == 0 or path.bytes[0] == '/');
        return path.bytes[0..path.len];
    }
};

pub const Entry = struct {
    found: bool = false,
    version: Token = .{},
    path: Path = .{},
};

pub const Index = struct {
    release: Token = .{},
    entries: [tables.count]Entry = @splat(.{}),
};

/// Resolves `link` (an absolute URL on `host`, an absolute path, or a path relative to
/// `base`, which ends in '/') into `out`, and checks it lies under /tranquility/.
pub fn resolve(base: []const u8, link: []const u8, out: *Path) PathError!void {
    assert(base.len > 0);
    try resolveUnder(&.{root}, base, link, out);
    assert(out.len >= root.len);
}

/// Resolves where a table's address redirects, as `resolve` does, to a file under
/// /tranquility/ or /blobs/.
pub fn resolveFile(base: []const u8, link: []const u8, out: *Path) PathError!void {
    assert(base.len > 0);
    try resolveUnder(&.{ root, files_root }, base, link, out);
    if (out.bytes[out.len - 1] == '/') return error.PathInvalid;
    assert(out.len > files_root.len);
}

fn resolveUnder(roots: []const []const u8, base: []const u8, link: []const u8, out: *Path) PathError!void {
    assert(base.len > 0 and base[base.len - 1] == '/');
    assert(base[0] == '/');
    const absolute = "https://" ++ host ++ "/";
    var rest = link;
    var prefix: []const u8 = base;
    if (std.mem.startsWith(u8, link, absolute)) {
        rest = link[absolute.len - 1 ..];
        prefix = "";
    } else if (link.len > 0 and link[0] == '/') {
        prefix = "";
    }
    if (prefix.len + rest.len > path_size_max) return error.PathInvalid;
    @memcpy(out.bytes[0..prefix.len], prefix);
    @memcpy(out.bytes[prefix.len..][0..rest.len], rest);
    out.len = @intCast(prefix.len + rest.len);
    // An empty link resolves to the base itself, so there is always a path to check.
    try check(out.bytes[0..out.len], roots);
}

/// Letters, digits and . _ - / only, under one of `roots`, with no empty or dot segment.
fn check(path: []const u8, roots: []const []const u8) PathError!void {
    assert(path.len <= path_size_max);
    assert(roots.len > 0);
    for (roots) |allowed| {
        if (std.mem.startsWith(u8, path, allowed)) break;
    } else return error.PathInvalid;
    for (path) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-', '/' => {},
        else => return error.PathInvalid,
    };
    var segments = std.mem.splitScalar(u8, path[1..], '/');
    var index: u32 = 0;
    while (segments.next()) |segment| : (index += 1) {
        assert(index < path_size_max);
        const last = segments.peek() == null;
        if (segment.len == 0 and !last) return error.PathInvalid;
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.PathInvalid;
    }
    assert(path[0] == '/');
}

/// Reads the index at `base` (its own path, ending in '/') into `index`.
pub fn parse(text: []const u8, base: []const u8, index: *Index) Error!void {
    assert(base.len > 0 and base[base.len - 1] == '/');
    assert(text.len < std.math.maxInt(u32));
    if (!std.unicode.utf8ValidateSlice(text)) return error.Syntax;
    index.* = .{};
    var reader: json.Reader = .init(text);
    reader.objectBegin() catch return error.Syntax;
    var name: [tables.member_name_size_max]u8 = undefined;
    var first = true;
    const members_max = text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        const member = name[0..@min(len, name.len)];
        if (len <= name.len and tables.among(tables.index_release, member)) {
            readToken(&reader, &index.release) catch return error.ReleaseInvalid;
        } else if (len <= name.len and tables.among(tables.index_tables, member)) {
            try readTables(&reader, base, index);
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    reader.end() catch return error.Syntax;
    if (index.release.len == 0) return error.ReleaseInvalid;
    assert(index.release.len <= token_size_max);
}

/// A string or a whole number, kept as text.
fn readToken(reader: *json.Reader, token: *Token) error{ Syntax, Invalid }!void {
    assert(reader.at > 0);
    var buffer: [token_size_max]u8 = undefined;
    var len: usize = 0;
    if (reader.atString()) {
        const full = try reader.string(&buffer);
        if (full > buffer.len) return error.Invalid;
        len = full;
    } else {
        const value = try reader.integer();
        len = (fits.print(&buffer, "{d}", .{value})).len;
    }
    try token.set(buffer[0..len]);
    assert(token.len == len);
}

/// The tables' object: each member is a table under its name, read when the app loads it.
fn readTables(reader: *json.Reader, base: []const u8, index: *Index) Error!void {
    assert(reader.at > 0);
    assert(base.len > 0);
    reader.objectBegin() catch return error.Syntax;
    var name: [tables.member_name_size_max]u8 = undefined;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        const table = if (len <= name.len) tableNamed(name[0..len]) else null;
        if (table) |which| {
            try readTable(reader, base, &index.entries[@backingInt(which)]);
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    assert(members < members_max);
}

/// The table the app loads whose name in the index is `name`, or null.
fn tableNamed(name: []const u8) ?tables.Table {
    assert(name.len <= tables.member_name_size_max);
    for (std.enums.values(tables.Table)) |table| {
        if (std.mem.eql(u8, table.file(), name)) return table;
    }
    return null;
}

/// One loaded table's object, into its `slot`.
fn readTable(reader: *json.Reader, base: []const u8, slot: *Entry) Error!void {
    assert(reader.at > 0);
    assert(base.len > 0);
    if (slot.found) return error.TableRepeated;
    reader.objectBegin() catch return error.Syntax;
    var entry: Entry = .{};
    var link: [path_size_max + 1]u8 = undefined;
    var link_len: ?u32 = null;
    var name: [tables.member_name_size_max]u8 = undefined;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        const member = name[0..@min(len, name.len)];
        if (len <= name.len and tables.among(tables.index_table_version, member)) {
            readToken(reader, &entry.version) catch |err| switch (err) {
                error.Syntax => return error.Syntax,
                error.Invalid => entry.version.len = 0,
            };
        } else if (len <= name.len and tables.among(tables.index_table_jsonl, member) and reader.atObject()) {
            link_len = try readLink(reader, &link);
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    if (entry.version.len == 0) return error.TableInvalid;
    const length = link_len orelse return error.TableInvalid;
    if (length > path_size_max) return error.TableInvalid;
    resolve(base, link[0..length], &entry.path) catch return error.TableInvalid;
    entry.found = true;
    slot.* = entry;
}

/// The jsonl object's url, copied into `out` (its full length returned, which may be
/// more than `out` holds: the caller refuses that).
fn readLink(reader: *json.Reader, out: *[path_size_max + 1]u8) Error!?u32 {
    assert(reader.at > 0);
    reader.objectBegin() catch return error.Syntax;
    var name: [tables.member_name_size_max]u8 = undefined;
    var result: ?u32 = null;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        if (len <= name.len and tables.among(tables.index_table_url, name[0..len]) and reader.atString()) {
            result = reader.string(out) catch return error.Syntax;
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    assert(members < members_max);
    return result;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn expectPath(base: []const u8, link: []const u8, expected: []const u8) !void {
    var path: Path = .{};
    try resolve(base, link, &path);
    try testing.expectEqualStrings(expected, path.slice());
}

test "index: links resolve under /tranquility/ only" {
    const base = "/tranquility/3142455/";
    try expectPath(base, "types.jsonl", "/tranquility/3142455/types.jsonl");
    try expectPath(base, "/tranquility/3142455/groups.jsonl", "/tranquility/3142455/groups.jsonl");
    try expectPath(base, "https://sde.evetech.net/tranquility/1/x.jsonl", "/tranquility/1/x.jsonl");
    try expectPath("/tranquility/latest/", "/tranquility/3142455/", "/tranquility/3142455/");
    const refused = [_][]const u8{
        "https://evil.example/tranquility/x",   "https://sde.evetech.net.evil/tranquility/x",
        "/other/x",                             "../x",
        "/tranquility/../etc",                  "/tranquility//x",
        "/tranquility/a b",                     "/tranquility/a?b",
        "/tranquility/a%2e",                    "//evil.example/tranquility/",
        "http://sde.evetech.net/tranquility/x",
    };
    for (refused) |link| {
        var path: Path = .{};
        try testing.expectError(error.PathInvalid, resolve(base, link, &path));
    }
    var long: [path_size_max]u8 = @splat('a');
    var path: Path = .{};
    try testing.expectError(error.PathInvalid, resolve(base, &long, &path));
}

test "index: a table's file may lie under /blobs/ too, on the same host" {
    const base = "/tranquility/3142455/";
    // Where CCP's server sent the app for categories.jsonl on 2026-12-25.
    const blob = "/blobs/d18645f30d42450d55a25d8e8cd1c9f57e16fd491c97b00f2233d5daec10fa43.jsonl";
    var path: Path = .{};
    try resolveFile(base, blob, &path);
    try testing.expectEqualStrings(blob, path.slice());
    try resolveFile(base, "https://sde.evetech.net" ++ blob, &path);
    try testing.expectEqualStrings(blob, path.slice());
    try resolveFile(base, "types.jsonl", &path);
    try testing.expectEqualStrings("/tranquility/3142455/types.jsonl", path.slice());
    // Only a table's redirect may: the index's own links stay under /tranquility/.
    try testing.expectError(error.PathInvalid, resolve(base, blob, &path));
    const refused = [_][]const u8{
        "https://evil.example/blobs/x.jsonl", "http://sde.evetech.net/blobs/x.jsonl",
        "//evil.example/blobs/x.jsonl",       "/blobs/../etc/x",
        "/blobs/",                            "/blobs",
        "/other/x.jsonl",                     "/tranquility/3142455/",
        "/blobs/a%2e",                        "",
    };
    for (refused) |link| try testing.expectError(error.PathInvalid, resolveFile(base, link, &path));
}

test "index: the release and each table loaded are read, the others dropped" {
    // The types entry is CCP's own, whole. The other two are made up: a table the app
    // doesn't load, and one with a number for its version and a relative link.
    const text =
        \\{"release":"20261217T111834Z","buildNumber":3857798,"releaseDate":"2026-12-17T11:18:34Z","tables":{
        \\"dogmaEffects":{"version":"7b1726b4","jsonl":{"url":"https://elsewhere.example/x"}},
        \\"mapSolarSystems":{"version":7,"jsonl":{"url":"mapSolarSystems.jsonl"}},
        \\"types":{"version":"07aa790460c86066de5a80240de27691cd786a26664f3a3971c238a7f6855010",
        \\"flatbuffers":{"binaryUrl":"https://sde.evetech.net/tranquility/20261217T111834Z/types.fb",
        \\"schemaUrl":"https://sde.evetech.net/tranquility/20261217T111834Z/types.fbs",
        \\"binarySchemaUrl":"https://sde.evetech.net/tranquility/20261217T111834Z/types.bfbs"},
        \\"jsonl":{"url":"https://sde.evetech.net/tranquility/20261217T111834Z/types.jsonl",
        \\"recordSchemaUrl":"https://sde.evetech.net/tranquility/20261217T111834Z/types.schema.json"},
        \\"record":{"urlTemplate":"https://sde.evetech.net/tranquility/20261217T111834Z/types/{key}.json",
        \\"schemaUrl":"https://sde.evetech.net/tranquility/20261217T111834Z/types.schema.json",
        \\"exampleUrl":"https://sde.evetech.net/tranquility/20261217T111834Z/types/0.json"}}}}
    ;
    var index: Index = .{};
    try parse(text, "/tranquility/latest/", &index);
    try testing.expectEqualStrings("20261217T111834Z", index.release.slice());
    const types = index.entries[@backingInt(tables.Table.types)];
    try testing.expect(types.found);
    try testing.expectEqualStrings("07aa790460c86066de5a80240de27691cd786a26664f3a3971c238a7f6855010", types.version.slice());
    try testing.expectEqualStrings("/tranquility/20261217T111834Z/types.jsonl", types.path.slice());
    const systems = index.entries[@backingInt(tables.Table.solar_systems)];
    try testing.expectEqualStrings("7", systems.version.slice());
    try testing.expectEqualStrings("/tranquility/latest/mapSolarSystems.jsonl", systems.path.slice());
    try testing.expect(!index.entries[@backingInt(tables.Table.groups)].found);
}

test "index: each bad index gives its named error" {
    const base = "/tranquility/1/";
    const cases = [_]struct { text: []const u8, err: Error }{
        .{ .text = "{\"tables\":{}}", .err = error.ReleaseInvalid },
        .{ .text = "{\"release\":\"a b\"}", .err = error.ReleaseInvalid },
        .{ .text = "{\"release\":1,\"tables\":{\"types\":{\"jsonl\":{\"url\":\"t\"}}}}", .err = error.TableInvalid },
        .{ .text = "{\"release\":1,\"tables\":{\"types\":{\"version\":\"v\"}}}", .err = error.TableInvalid },
        .{ .text = "{\"release\":1,\"tables\":{\"types\":{\"version\":\"v\",\"jsonl\":{\"url\":\"/x\"}}}}", .err = error.TableInvalid },
        .{ .text = "{\"release\":1,\"tables\":{\"types\":{\"version\":\"v\",\"jsonl\":{\"url\":\"t\"}}," ++
            "\"types\":{\"version\":\"v\",\"jsonl\":{\"url\":\"t\"}}}}", .err = error.TableRepeated },
        // A list of tables, or a loaded table that isn't an object.
        .{ .text = "{\"release\":1,\"tables\":[{\"name\":\"types\",\"version\":\"v\",\"jsonl\":{\"url\":\"t\"}}]}", .err = error.Syntax },
        .{ .text = "{\"release\":1,\"tables\":{\"types\":\"v\"}}", .err = error.Syntax },
        .{ .text = "{\"release\":1", .err = error.Syntax },
        .{ .text = "[]", .err = error.Syntax },
    };
    for (cases) |case| {
        var index: Index = .{};
        try testing.expectError(case.err, parse(case.text, base, &index));
    }
}
