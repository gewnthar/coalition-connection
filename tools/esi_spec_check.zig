//! Checks ESI's published spec (its openapi.json, for the compatibility date the app sends)
//! against what the app needs of it (src/esi/spec.zig): every route of src/esi/route.zig
//! is in the spec with its method, takes the scope the app asks for it, and still answers
//! with every field its parser requires. Then prints the spec's own text for the routes
//! the app means to read next.
//!
//! `zig build esi-spec -- <openapi.json>`; tools/esi_spec_check.sh downloads the file.
//! Prints each breach as "FAILED: ..." and exits 1 if there is one. Like the other tools
//! it reads its input whole at startup, into an arena. Never installed.

const std = @import("std");
const assert = std.debug.assert;
const app = @import("coalition_connection");
const spec = app.esi.spec;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The largest spec read. Reason: ESI's is some 1 MiB.
const spec_size_max: u32 = 32 * 1024 * 1024;
/// References followed from one schema. Reason: ESI's go one deep.
const refs_max: u32 = 16;
/// Dots in one field's path.
const depth_max: u32 = 8;

const usage = "usage: esi_spec_check <openapi.json>\n";

pub fn main(init: std.process.Init) u8 {
    const vector = init.minimal.args.vector;
    const arena = init.arena.allocator();
    assert(vector.len >= 1);
    if (vector.len != 2) {
        std.debug.print(usage, .{});
        return 2;
    }
    var output: std.Io.Writer.Allocating = .init(arena);
    const breaches = run(arena, init.io, std.mem.span(vector[1]), &output.writer) catch |err| {
        std.debug.print("{s}esi_spec_check: {t}\n", .{ output.written(), err });
        return 1;
    };
    std.debug.print("{s}", .{output.written()});
    assert(breaches == 0 or output.written().len > 0);
    return if (breaches == 0) 0 else 1;
}

fn run(arena: Allocator, io: std.Io, path: []const u8, out: *std.Io.Writer) !u32 {
    assert(path.len > 0);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(spec_size_max));
    const root = try std.json.parseFromSliceLeaky(Value, arena, text, .{});
    const breaches = try check(root, out);
    try out.print("{d} routes checked, {d} breaches.\n\n", .{ spec.entries.len, breaches });
    try printComing(root, out);
    assert(breaches <= spec.entries.len * 64);
    return breaches;
}

/// Checks every route; returns the breaches, each printed.
pub fn check(root: Value, out: *std.Io.Writer) !u32 {
    const paths = objectField(root, "paths") orelse {
        try out.print("FAILED: the spec has no paths\n", .{});
        return 1;
    };
    var breaches: u32 = 0;
    for (&spec.entries) |*entry| {
        var buffer: [128]u8 = undefined;
        const path = spec.pathOf(entry, &buffer);
        const method = spec.methodOf(entry);
        const operation = objectField(objectField(paths, path) orelse .null, method) orelse {
            try out.print("FAILED: {t}: {s} {s} isn't in the spec\n", .{ entry.route, method, path });
            breaches += 1;
            continue;
        };
        if (entry.scope) |scope| {
            if (!takesScope(operation, scope)) {
                try out.print("FAILED: {t}: {s} {s} doesn't take the scope {s}\n", .{ entry.route, method, path, scope });
                breaches += 1;
            }
        }
        breaches += try checkFields(root, entry, operation, out);
    }
    assert(breaches <= spec.entries.len * 64);
    return breaches;
}

fn checkFields(root: Value, entry: *const spec.Entry, operation: Value, out: *std.Io.Writer) !u32 {
    assert(entry.fields.len <= 64);
    if (entry.fields.len == 0) return 0;
    const answer = objectField(objectField(objectField(objectField(operation, "responses") orelse .null, "200") orelse .null, "content") orelse .null, "application/json");
    const schema = objectField(answer orelse .null, "schema") orelse {
        try out.print("FAILED: {t}: the spec gives no JSON answer for 200\n", .{entry.route});
        return 1;
    };
    var breaches: u32 = 0;
    for (entry.fields) |field| {
        if (fieldOf(root, schema, field) == null) {
            try out.print("FAILED: {t}: the answer has no field {s}\n", .{ entry.route, field });
            breaches += 1;
        } else if (!requiredIn(root, schema, field)) {
            // Not a breach: ESI's spec leaves many fields optional that it always sends.
            try out.print("Note: {t}: the spec doesn't mark {s} required, and the parser requires it\n", .{ entry.route, field });
        }
    }
    assert(breaches <= entry.fields.len);
    return breaches;
}

/// Whether one of the operation's security requirements lists `scope`.
fn takesScope(operation: Value, scope: []const u8) bool {
    assert(scope.len > 0);
    const security = objectField(operation, "security") orelse return false;
    if (security != .array) return false;
    for (security.array.items) |requirement| {
        if (requirement != .object) continue;
        for (requirement.object.values()) |names| {
            if (names != .array) continue;
            for (names.array.items) |name| {
                if (name == .string and std.mem.eql(u8, name.string, scope)) return true;
            }
        }
    }
    return false;
}

/// The schema of `field` (dots go into objects) in `schema`, looking into arrays for
/// their elements; null when there is none.
pub fn fieldOf(root: Value, schema: Value, field: []const u8) ?Value {
    assert(field.len > 0);
    var at = elementsOf(root, schema) orelse return null;
    var parts = std.mem.splitScalar(u8, field, '.');
    var depth: u32 = 0;
    while (parts.next()) |part| : (depth += 1) {
        if (depth == depth_max) return null;
        const properties = objectField(at, "properties") orelse return null;
        at = elementsOf(root, objectField(properties, part) orelse return null) orelse return null;
    }
    assert(depth >= 1);
    return at;
}

/// Whether the object holding `field`'s last part lists it as required.
fn requiredIn(root: Value, schema: Value, field: []const u8) bool {
    assert(field.len > 0);
    const dot = std.mem.findScalarLast(u8, field, '.');
    const holder = if (dot) |at| fieldOf(root, schema, field[0..at]) orelse return false else elementsOf(root, schema) orelse return false;
    const name = if (dot) |at| field[at + 1 ..] else field;
    assert(name.len > 0);
    const required = objectField(holder, "required") orelse return false;
    if (required != .array) return false;
    for (required.array.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, name)) return true;
    }
    return false;
}

/// `schema` with its references followed and, for an array, its elements'.
fn elementsOf(root: Value, schema: Value) ?Value {
    var at = schema;
    var count: u32 = 0;
    while (count < refs_max) : (count += 1) {
        if (objectField(at, "$ref")) |reference| {
            at = resolve(root, reference) orelse return null;
        } else if (objectField(at, "items")) |items| {
            at = items;
        } else return at;
    }
    return null;
}

/// The value a local reference ("#/components/schemas/X") names.
fn resolve(root: Value, reference: Value) ?Value {
    if (reference != .string) return null;
    if (!std.mem.startsWith(u8, reference.string, "#/")) return null;
    var at = root;
    var parts = std.mem.splitScalar(u8, reference.string[2..], '/');
    var depth: u32 = 0;
    while (parts.next()) |part| : (depth += 1) {
        if (depth == depth_max) return null;
        at = objectField(at, part) orelse return null;
    }
    return at;
}

fn objectField(value: Value, name: []const u8) ?Value {
    assert(name.len > 0);
    if (value != .object) return null;
    return value.object.get(name);
}

/// Prints the spec's text for each coming route; a path ending in "/" names every route
/// below it.
fn printComing(root: Value, out: *std.Io.Writer) !void {
    const paths = objectField(root, "paths") orelse return;
    assert(paths == .object);
    for (spec.coming) |wanted| {
        const below = wanted[wanted.len - 1] == '/';
        var found = false;
        for (paths.object.keys(), paths.object.values()) |path, item| {
            const match = if (below) std.mem.startsWith(u8, path, wanted) else std.mem.eql(u8, path, wanted);
            if (!match) continue;
            found = true;
            try out.print("== {s}\n", .{path});
            try std.json.Stringify.value(item, .{ .whitespace = .indent_2 }, out);
            try out.print("\n", .{});
        }
        if (!found) try out.print("== {s}: not in the spec\n", .{wanted});
    }
    try printNamed(root, out);
}

/// Words that name what the coming routes are about: every path, and every schema, whose
/// name holds one is printed too, so a route moved or renamed still shows.
const coming_words = [_][]const u8{ "planet", "Planet", "contract", "Contract", "project", "Project", "ercenary" };

fn printNamed(root: Value, out: *std.Io.Writer) !void {
    assert(coming_words.len > 0);
    const paths = objectField(root, "paths") orelse return;
    assert(paths == .object);
    for (paths.object.keys()) |path| {
        if (holdsComingWord(path)) try out.print("== path {s}\n", .{path});
    }
    const schemas = objectField(objectField(root, "components") orelse return, "schemas") orelse return;
    if (schemas != .object) return;
    for (schemas.object.keys(), schemas.object.values()) |name, item| {
        if (!holdsComingWord(name)) continue;
        try out.print("== schema {s}\n", .{name});
        try std.json.Stringify.value(item, .{ .whitespace = .indent_2 }, out);
        try out.print("\n", .{});
    }
}

fn holdsComingWord(name: []const u8) bool {
    assert(coming_words.len > 0);
    for (coming_words) |word| {
        assert(word.len > 0);
        if (std.mem.find(u8, name, word) != null) return true;
    }
    return false;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const test_spec =
    \\{"paths": {"/characters/{character_id}/skills": {"get": {"security": [{"OAuth2": ["esi-skills.read_skills.v1"]}],
    \\  "responses": {"200": {"content": {"application/json": {"schema": {"$ref": "#/components/schemas/Skills"}}}}}}}},
    \\ "components": {"schemas": {"Skills": {"type": "object", "required": ["total_sp"], "properties": {"total_sp": {"type": "integer"},
    \\  "skills": {"type": "array", "items": {"type": "object", "properties": {"skill_id": {"type": "integer"}}}}}}}}}
;

test "esi spec: a field is found through references and arrays, and a missing one isn't" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const root = try std.json.parseFromSliceLeaky(Value, arena.allocator(), test_spec, .{});
    const operation = objectField(objectField(objectField(root, "paths").?, "/characters/{character_id}/skills").?, "get").?;
    const schema = objectField(objectField(objectField(objectField(objectField(operation, "responses").?, "200").?, "content").?, "application/json").?, "schema").?;
    try testing.expect(fieldOf(root, schema, "total_sp") != null);
    try testing.expect(fieldOf(root, schema, "skills.skill_id") != null);
    try testing.expect(fieldOf(root, schema, "skills.level") == null);
    try testing.expect(fieldOf(root, schema, "unallocated_sp") == null);
    try testing.expect(takesScope(operation, "esi-skills.read_skills.v1"));
    try testing.expect(!takesScope(operation, "esi-skills.read_skillqueue.v1"));
    try testing.expect(requiredIn(root, schema, "total_sp"));
    try testing.expect(!requiredIn(root, schema, "skills.skill_id"));
}

test "esi spec: a route with the wrong method, or without the scope, is a breach" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const wrong =
        \\{"paths": {"/characters/{character_id}/skills": {"get": {"security": [{"OAuth2": ["esi-skills.read_skillqueue.v1"]}]}},
        \\ "/universe/names": {"get": {}}}}
    ;
    const root = try std.json.parseFromSliceLeaky(Value, arena.allocator(), wrong, .{});
    var output: std.Io.Writer.Allocating = .init(arena.allocator());
    _ = try check(root, &output.writer);
    try testing.expect(std.mem.find(u8, output.written(), "FAILED: skills: get /characters/{character_id}/skills doesn't take the scope esi-skills.read_skills.v1\n") != null);
    try testing.expect(std.mem.find(u8, output.written(), "FAILED: names: post /universe/names isn't in the spec\n") != null);
}

test "esi spec: a path or schema named by a coming word is printed, and another isn't" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text =
        \\{"paths": {"/universe/moons/{moon_id}": {}, "/universe/planets/{planet_id}": {}},
        \\ "components": {"schemas": {"UniversePlanetsGet": {"type": "object"}, "Skills": {"type": "object"}}}}
    ;
    const root = try std.json.parseFromSliceLeaky(Value, arena.allocator(), text, .{});
    var output: std.Io.Writer.Allocating = .init(arena.allocator());
    try printNamed(root, &output.writer);
    try testing.expect(std.mem.find(u8, output.written(), "== path /universe/planets/{planet_id}\n") != null);
    try testing.expect(std.mem.find(u8, output.written(), "== schema UniversePlanetsGet\n") != null);
    try testing.expect(std.mem.find(u8, output.written(), "moons") == null);
    try testing.expect(std.mem.find(u8, output.written(), "Skills") == null);
}

test "esi spec: every route missing is a breach, and the skills route as given has three" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const root = try std.json.parseFromSliceLeaky(Value, arena.allocator(), test_spec, .{});
    var output: std.Io.Writer.Allocating = .init(arena.allocator());
    const breaches = try check(root, &output.writer);
    // Every other route is missing; skills lacks three of its parser's fields.
    try testing.expectEqual(@as(u32, spec.entries.len - 1 + 3), breaches);
    try testing.expect(std.mem.find(u8, output.written(), "FAILED: skills: the answer has no field skills.trained_skill_level\n") != null);
    try testing.expect(std.mem.find(u8, output.written(), "FAILED: skills: get") == null);
}
