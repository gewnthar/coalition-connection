//! Checks the code rules CONTRIBUTING.md names on every .zig file under src, fuzz, sim and
//! tools, parsed with std.zig.Ast: no function over 70 lines, counted from `fn` to its
//! closing brace; no functions that call themselves or each other in a circle, followed
//! through `self`, the file's own types and the files it imports; and an assertion in every
//! app function of 8 lines or more. A function that returns a type is judged by the
//! functions inside it. Tests, stand-ins, fuzz, sim and tools are left out of the assertion
//! rule only. It also counts the app functions of 8 lines or more with just one assertion,
//! and fails when there are more than `one_assertion_max`.
//!
//! In app code, every `catch unreachable` needs a proof before it in the same function: a
//! `comptime assert(...)` that the longest possible output fits, a comparison such as
//! `comptime assert(longest <= buffer.len)`. Where the input comes from
//! storage or the network there is no such proof: return a named error instead. A
//! `catch unreachable` outside any function runs at compile time and is its own proof.
//!
//! Prints each breach on stderr as "path:line: rule: function" and exits 1 if there is one;
//! a clean tree prints nothing. Built and run by `zig build rules` and by `zig build test`;
//! never installed. Like the other tools it reads its input whole at startup, into an arena.

const std = @import("std");
const assert = std.debug.assert;
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

pub const function_lines_max: u32 = 70;
pub const assertion_lines_min: u32 = 8;

/// The app functions of 8 lines or more with just one assertion. Later changes may only
/// lower it.
pub const one_assertion_max: u32 = 102;

/// An app function of 8 lines or more that has nothing honest to assert, and why.
pub const Exempt = struct {
    path: []const u8,
    name: []const u8,
    reason: []const u8,
};

pub const exempt = [_]Exempt{
    .{ .path = "src/admin/group_reads.zig", .name = "decode", .reason = "decodes a stored value: every check is a named error" },
    .{ .path = "src/esi/character_parts.zig", .name = "routeOf", .reason = "a table: one switch over every case" },
    .{ .path = "src/esi/character_parts.zig", .name = "scope", .reason = "a table: one switch over every case" },
    .{ .path = "src/esi/character_store.zig", .name = "planTypes", .reason = "builds a fixed list of column types at compile time" },
    .{ .path = "src/esi/route.zig", .name = "info", .reason = "a table: one switch over every case" },
    .{ .path = "src/esi/route.zig", .name = "tokenValid", .reason = "checks outside input: answers false instead of asserting" },
    .{ .path = "src/html/render.zig", .name = "markup", .reason = "runs at compile time: its checks are compile errors" },
    .{ .path = "src/html/render.zig", .name = "rawTextName", .reason = "reads outside text: every path is an answer" },
    .{ .path = "src/live/account_page.zig", .name = "buildRegions", .reason = "runs at compile time: its checks are compile errors" },
    .{ .path = "src/live/connection_state.zig", .name = "transition", .reason = "its check is the panic on a step the table doesn't allow" },
    .{ .path = "src/live/my_characters_page.zig", .name = "numberKey", .reason = "a table: one switch over every case" },
    .{ .path = "src/live/my_characters_page.zig", .name = "reasonText", .reason = "a table: one switch over every case" },
    .{ .path = "src/live/my_characters_page.zig", .name = "textKey", .reason = "a table: one switch over every case" },
    .{ .path = "src/mail/queue.zig", .name = "refusal", .reason = "a table: looks up a code Postgres sent" },
    .{ .path = "src/net/hosts.zig", .name = "name", .reason = "a table: one switch over every case" },
    .{ .path = "src/pg/query.zig", .name = "decodeBool", .reason = "decodes a stored value: every check is a named error" },
    .{ .path = "src/storage/groups.zig", .name = "act", .reason = "the test model's table: one switch over every case" },
    .{ .path = "src/storage/groups.zig", .name = "after", .reason = "the test model's table: one switch over every case" },
    .{ .path = "src/storage/groups.zig", .name = "parameterTypes", .reason = "a table: one switch over every case" },
    .{ .path = "src/storage/groups.zig", .name = "shapeOf", .reason = "a table: one switch over every case" },
    .{ .path = "src/tokens/store.zig", .name = "decodeSealed", .reason = "decodes a stored value: every check is a named error" },
    .{ .path = "src/users/contact.zig", .name = "decodeOptional", .reason = "decodes a stored value: every check is a named error" },
    .{ .path = "src/users/contact.zig", .name = "sealedColumns", .reason = "builds SQL text at compile time" },
    .{ .path = "src/users/my_characters.zig", .name = "listTypes", .reason = "builds a fixed list of column types at compile time" },
    .{ .path = "src/users/my_characters.zig", .name = "testListRow", .reason = "a test helper other files' tests share" },
};

/// An app function whose `catch unreachable` has no comptime proof, and why it can't fail.
pub const unreachable_exempt = [_]Exempt{
    .{ .path = "src/io/real.zig", .name = "queue", .reason = "fewer than slots_count are in flight, asserted above, so the ring has an entry" },
    .{ .path = "src/live/login_callback.zig", .name = "redirectEve", .reason = "urlFor refuses only scopes it doesn't know, and checkRedirect checked every one at start" },
    .{ .path = "src/live/planets_page.zig", .name = "lineOf", .reason = "writeChain worked the same line out once already" },
    .{ .path = "src/main.zig", .name = "submitPhase", .reason = "the only job, asserted above: the queue refuses only when every job is open" },
    .{ .path = "src/main.zig", .name = "checkSchema", .reason = "the only job, asserted above: the queue refuses only when every job is open" },
    .{ .path = "src/main.zig", .name = "checkTokens", .reason = "the only job, asserted above: the queue refuses only when every job is open" },
    .{ .path = "src/pg/driver.zig", .name = "dispatch", .reason = "the slot is idle, asserted above, the one state acquireSlot takes" },
    .{ .path = "src/pg/startup.zig", .name = "feed", .reason = "a test harness: the tests frame their own bytes" },
    .{ .path = "src/sde/store.zig", .name = "keepNames", .reason = "the index checked the release and version before the batch was read" },
    .{ .path = "src/valkey/driver.zig", .name = "dispatch", .reason = "the slot is idle, asserted above, the one state acquireSlot takes" },
};

const directories = [_][]const u8{ "src", "fuzz", "sim", "tools" };
const files_max: u32 = 2048;
const file_bytes_max: u32 = 8 << 20;
/// The most containers one file may nest, and the most links an alias may follow.
const depth_max: u32 = 64;
/// The most identifiers in one call's `a.b.c(` chain that are resolved.
const chain_max: u32 = 16;
const none: u32 = std.math.maxInt(u32);

const Container = struct {
    file: u32,
    parent: u32,
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
};

const Target = union(enum) {
    container: u32,
    file: []const u8,
    member: struct { path: []const u8, name: []const u8 },
};

const Symbol = struct {
    scope: u32,
    name: []const u8,
    target: Target,
};

const Parameter = struct {
    name: []const u8,
    type_name: []const u8,
};

const Function = struct {
    file: u32,
    scope: u32,
    name: []const u8,
    line: u32,
    lines: u32,
    assertions: u32,
    returns_type: bool,
    app: bool,
    body_first: Ast.TokenIndex,
    body_last: Ast.TokenIndex,
    parameters: []const Parameter,
    callees: std.ArrayList(u32) = .empty,
    /// The functions it names as values, as in `runInChild(child)`: never a call, so only
    /// for telling test code apart.
    named: std.ArrayList(u32) = .empty,
    /// The function whose body declares this one, or `none`.
    parent: u32 = none,
    /// A test block, kept only for the calls it makes.
    test_block: bool = false,
    /// An app file's function that only tests call, judged as test code.
    test_only: bool = false,
    /// Declared `pub`, so callers this checker can't follow may exist: never test only.
    public: bool = false,
};

const File = struct {
    path: []const u8,
    tree: Ast,
    line_starts: []const u32,
    root: u32,
};

pub const Result = struct {
    breaches: u32 = 0,
    one_assertion: u32 = 0,
};

pub const Checker = struct {
    arena: Allocator,
    files: std.ArrayList(File) = .empty,
    containers: std.ArrayList(Container) = .empty,
    symbols: std.ArrayList(Symbol) = .empty,
    functions: std.ArrayList(Function) = .empty,

    /// Parses `source` as the file at `path` (relative to the repository, with `/`).
    pub fn addFile(checker: *Checker, path: []const u8, source: [:0]const u8) !void {
        assert(path.len > 0 and source.len <= file_bytes_max);
        assert(checker.files.items.len < files_max);
        const tree = try Ast.parse(checker.arena, source, .{});
        if (tree.errors.len > 0) return error.ParseFailed;
        const file: u32 = @intCast(checker.files.items.len);
        try checker.files.append(checker.arena, .{
            .path = path,
            .tree = tree,
            .line_starts = try lineStarts(checker.arena, source),
            .root = @intCast(checker.containers.items.len),
        });
        try checker.addContainers(file);
        try checker.addSymbols(file);
        try checker.addFunctions(file);
        assert(checker.files.items.len == file + 1);
    }

    fn addContainers(checker: *Checker, file: u32) !void {
        const tree = &checker.files.items[file].tree;
        const first = checker.containers.items.len;
        assert(first == checker.files.items[file].root);
        try checker.containers.append(checker.arena, .{
            .file = file,
            .parent = none,
            .first = 0,
            .last = @intCast(tree.tokens.len - 1),
        });
        // Node 0 is the file's root, already added.
        for (1..tree.nodes.len) |index| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
            var buffer: [2]Ast.Node.Index = undefined;
            if (tree.fullContainerDecl(&buffer, node) == null) continue;
            try checker.containers.append(checker.arena, .{
                .file = file,
                .parent = none,
                .first = tree.firstToken(node),
                .last = tree.lastToken(node),
            });
        }
        const added = checker.containers.items[first..];
        for (added[1..]) |*container| {
            container.parent = @intCast(first + innermost(added, container.first, container.last));
        }
        assert(added[0].parent == none);
    }

    fn addSymbols(checker: *Checker, file: u32) !void {
        const tree = &checker.files.items[file].tree;
        const symbols_before = checker.symbols.items.len;
        for (0..tree.nodes.len) |index| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
            const decl = tree.fullVarDecl(node) orelse continue;
            const init = decl.ast.init_node.unwrap() orelse continue;
            const name_token = decl.ast.mut_token + 1;
            const scope = checker.scopeOf(file, name_token);
            const target = try checker.targetOf(file, scope, init) orelse continue;
            try checker.symbols.append(checker.arena, .{
                .scope = scope,
                .name = tree.tokenSlice(name_token),
                .target = target,
            });
        }
        assert(checker.symbols.items.len >= symbols_before);
        assert(checker.symbols.items.len - symbols_before <= tree.nodes.len);
    }

    /// What a declaration's value names, when it is a type this checker can follow: a
    /// container written there, `@This()`, an imported file or a declaration in one.
    fn targetOf(checker: *Checker, file: u32, scope: u32, init: Ast.Node.Index) !?Target {
        const tree = &checker.files.items[file].tree;
        assert(scope < checker.containers.items.len);
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, init) != null) {
            const found = checker.containerAt(file, tree.firstToken(init)) orelse return null;
            return .{ .container = found };
        }
        if (tree.nodeTag(init) == .field_access) {
            const data = tree.nodeData(init).node_and_token;
            const path = try checker.importPath(file, data[0]) orelse return null;
            return .{ .member = .{ .path = path, .name = tree.tokenSlice(data[1]) } };
        }
        const builtin = tree.tokenSlice(tree.nodeMainToken(init));
        if (std.mem.eql(u8, builtin, "@This")) return .{ .container = scope };
        const path = try checker.importPath(file, init) orelse return null;
        assert(path.len > 0);
        return .{ .file = path };
    }

    /// The repository path `@import("x.zig")` names, if `node` is one.
    fn importPath(checker: *Checker, file: u32, node: Ast.Node.Index) !?[]const u8 {
        const tree = &checker.files.items[file].tree;
        if (tree.nodeTag(node) != .builtin_call_two) return null;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return null;
        var buffer: [2]Ast.Node.Index = undefined;
        const parameters = tree.builtinCallParams(&buffer, node) orelse return null;
        if (parameters.len != 1 or tree.nodeTag(parameters[0]) != .string_literal) return null;
        const literal = tree.tokenSlice(tree.nodeMainToken(parameters[0]));
        assert(literal.len >= 2 and literal[0] == '"');
        const relative = literal[1 .. literal.len - 1];
        if (!std.mem.endsWith(u8, relative, ".zig")) return null;
        const directory = std.fs.path.dirnamePosix(checker.files.items[file].path) orelse "";
        return try joinPath(checker.arena, directory, relative);
    }

    fn addFunctions(checker: *Checker, file: u32) !void {
        const tree = &checker.files.items[file].tree;
        const path = checker.files.items[file].path;
        const app = isApp(path);
        const functions_before = checker.functions.items.len;
        for (0..tree.nodes.len) |index| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
            if (tree.nodeTag(node) == .test_decl) try checker.addTest(file, node);
            if (tree.nodeTag(node) != .fn_decl) continue;
            const proto_node, const body = tree.nodeData(node).node_and_node;
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, proto_node) orelse continue;
            const name_token = proto.name_token orelse continue;
            const fn_token = proto.ast.fn_token;
            const body_last = tree.lastToken(body);
            const line = checker.lineOf(file, fn_token);
            const returns = proto.ast.return_type.unwrap();
            try checker.functions.append(checker.arena, .{
                .file = file,
                .scope = checker.scopeOf(file, fn_token),
                .name = tree.tokenSlice(name_token),
                .line = line,
                .lines = checker.lineOf(file, body_last) - line + 1,
                .assertions = countAssertions(tree, tree.firstToken(body), body_last),
                .returns_type = returns != null and tree.nodeTag(returns.?) == .identifier and
                    std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(returns.?)), "type"),
                .app = app and !insideTest(tree, fn_token) and !usesTesting(tree, tree.firstToken(body), body_last),
                .body_first = tree.firstToken(body),
                .body_last = body_last,
                .parameters = try parametersOf(checker.arena, tree, fn_token, tree.firstToken(body)),
                .public = isPublic(tree, fn_token),
            });
        }
        assert(checker.functions.items.len >= functions_before);
    }

    fn addTest(checker: *Checker, file: u32, node: Ast.Node.Index) !void {
        const tree = &checker.files.items[file].tree;
        assert(tree.nodeTag(node) == .test_decl);
        const body = tree.nodeData(node).opt_token_and_node[1];
        const first = tree.firstToken(node);
        try checker.functions.append(checker.arena, .{
            .file = file,
            .scope = checker.scopeOf(file, first),
            .name = "test",
            .line = checker.lineOf(file, first),
            .lines = 0,
            .assertions = 0,
            .returns_type = false,
            .app = false,
            .body_first = tree.firstToken(body),
            .body_last = tree.lastToken(body),
            .parameters = &.{},
            .test_block = true,
        });
        assert(tree.firstToken(body) < tree.lastToken(body));
    }

    /// Marks the app files' functions that tests call and app code doesn't, after the
    /// calls are resolved. Marking one can leave its own callees with only test callers, so
    /// it repeats until nothing changes.
    fn markTestOnly(checker: *Checker) !void {
        const functions = checker.functions.items;
        const by_app = try checker.arena.alloc(bool, functions.len);
        const by_test = try checker.arena.alloc(bool, functions.len);
        for (0..functions.len + 1) |_| {
            @memset(by_app, false);
            @memset(by_test, false);
            for (functions) |caller| {
                const app_side = caller.app and !caller.test_only and !caller.test_block;
                const seen = if (app_side) by_app else by_test;
                for (caller.callees.items) |callee| seen[callee] = true;
                for (caller.named.items) |named| seen[named] = true;
            }
            for (functions, 0..) |function, index| {
                if (function.parent == none) continue;
                const parent = functions[function.parent];
                const app_side = parent.app and !parent.test_only and !parent.test_block;
                if (app_side) by_app[index] = true else by_test[index] = true;
            }
            var changed = false;
            for (functions, by_app, by_test) |*function, app, tested| {
                if (!function.app or function.public or function.test_only or app or !tested) continue;
                // A call the checker can't follow, such as `slot.f()`, still names it.
                if (checker.namedByApp(function)) continue;
                function.test_only = true;
                changed = true;
            }
            if (!changed) break;
        } else unreachable;
        assert(by_app.len == functions.len);
    }

    /// Whether any app-side function of the same file, other than `function` itself,
    /// names it anywhere in its body, resolved or not.
    fn namedByApp(checker: *const Checker, function: *const Function) bool {
        const tree = &checker.files.items[function.file].tree;
        assert(function.app and !function.test_block);
        for (checker.functions.items) |*other| {
            if (other.file != function.file or other == function) continue;
            if (!other.app or other.test_only or other.test_block) continue;
            var token = other.body_first;
            while (token < other.body_last) : (token += 1) {
                if (tree.tokenTag(token) != .identifier) continue;
                if (std.mem.eql(u8, tree.tokenSlice(token), function.name)) return true;
            }
        }
        assert(function.name.len > 0);
        return false;
    }

    /// The smallest container of `file` around `token`.
    fn scopeOf(checker: *const Checker, file: u32, token: Ast.TokenIndex) u32 {
        const root = checker.files.items[file].root;
        const end = if (file + 1 < checker.files.items.len)
            checker.files.items[file + 1].root
        else
            checker.containers.items.len;
        const found = root + innermost(checker.containers.items[root..end], token, token);
        assert(checker.containers.items[found].file == file);
        assert(checker.containers.items[found].first <= token);
        return found;
    }

    /// The container of `file` that starts at `token`.
    fn containerAt(checker: *const Checker, file: u32, token: Ast.TokenIndex) ?u32 {
        const root = checker.files.items[file].root;
        assert(root < checker.containers.items.len);
        for (checker.containers.items[root..], root..) |container, index| {
            if (container.file != file) break;
            if (container.first == token and index != root) return @intCast(index);
        }
        return null;
    }

    fn lineOf(checker: *const Checker, file: u32, token: Ast.TokenIndex) u32 {
        const starts = checker.files.items[file].line_starts;
        const offset = checker.files.items[file].tree.tokenStart(token);
        assert(starts.len > 0 and starts[0] == 0);
        // The last line start at or before the offset, by halving.
        var low: usize = 0;
        var high: usize = starts.len;
        for (0..64) |_| {
            if (high - low <= 1) break;
            const middle = low + (high - low) / 2;
            if (starts[middle] <= offset) low = middle else high = middle;
        } else unreachable;
        assert(starts[low] <= offset);
        return @intCast(low + 1);
    }

    /// Resolves every call of every function, then reports what breaks the rules.
    pub fn check(checker: *Checker, writer: *std.Io.Writer, exempted: []const Exempt, limit: u32) !Result {
        return checker.checkWith(writer, exempted, &unreachable_exempt, limit);
    }

    pub fn checkWith(
        checker: *Checker,
        writer: *std.Io.Writer,
        exempted: []const Exempt,
        unproven: []const Exempt,
        limit: u32,
    ) !Result {
        assert(checker.files.items.len <= files_max);
        for (checker.functions.items, 0..) |*function, index| {
            try checker.resolveCalls(@intCast(index), function);
        }
        checker.findParents();
        try checker.markTestOnly();
        var result: Result = .{};
        try checker.checkFunctions(writer, exempted, &result);
        try checker.checkUnreachables(writer, unproven, &result);
        try checker.checkCircles(writer, &result);
        if (result.one_assertion > limit) {
            try writer.print("tools/rules_check.zig: assertions: {d} app functions of {d} lines or more " ++
                "have just one assertion, more than the limit of {d}\n", .{ result.one_assertion, assertion_lines_min, limit });
            result.breaches += 1;
        }
        assert(result.breaches >= @intFromBool(result.one_assertion > limit));
        return result;
    }

    fn checkFunctions(checker: *Checker, writer: *std.Io.Writer, exempted: []const Exempt, result: *Result) !void {
        const used = try checker.arena.alloc(bool, exempted.len);
        @memset(used, false);
        for (checker.functions.items) |function| {
            if (function.returns_type or function.test_block) continue;
            const path = checker.files.items[function.file].path;
            if (function.lines > function_lines_max) {
                try writer.print("{s}:{d}: length: {s} has {d} lines, more than {d}\n", .{ path, function.line, function.name, function.lines, function_lines_max });
                result.breaches += 1;
            }
            if (!function.app or function.test_only or function.lines < assertion_lines_min) continue;
            if (function.assertions == 1) result.one_assertion += 1;
            if (function.assertions > 0) continue;
            if (findExempt(exempted, path, function.name)) |index| {
                used[index] = true;
                continue;
            }
            try writer.print("{s}:{d}: assertions: {s} has {d} lines and no assertion\n", .{ path, function.line, function.name, function.lines });
            result.breaches += 1;
        }
        for (exempted, used) |entry, was_used| {
            if (was_used) continue;
            try writer.print("tools/rules_check.zig: exempt: {s} in {s} is not an app function of {d} lines or more " ++
                "without an assertion\n", .{ entry.name, entry.path, assertion_lines_min });
            result.breaches += 1;
        }
        assert(used.len == exempted.len);
    }

    /// Reports each app function with a `catch unreachable` that no comptime assertion
    /// before it, in the same function, proves.
    fn checkUnreachables(checker: *Checker, writer: *std.Io.Writer, unproven: []const Exempt, result: *Result) !void {
        const used = try checker.arena.alloc(bool, unproven.len);
        @memset(used, false);
        const breaches_before = result.breaches;
        for (checker.functions.items, 0..) |function, index| {
            if (function.returns_type or function.test_block or !function.app or function.test_only) continue;
            const line = checker.firstUnproven(@intCast(index)) orelse continue;
            const path = checker.files.items[function.file].path;
            if (findExempt(unproven, path, function.name)) |entry| {
                used[entry] = true;
                continue;
            }
            try writer.print("{s}:{d}: unreachable: {s} has a catch unreachable without a proof. Put " ++
                "`comptime assert(<longest output> <= <buffer length>);` before it in {s}, or return a " ++
                "named error when the input comes from storage or the network\n", .{ path, line, function.name, function.name });
            result.breaches += 1;
        }
        for (unproven, used) |entry, was_used| {
            if (entry.reason.len == 0) {
                try writer.print("tools/rules_check.zig: unreachable_exempt: {s} in {s} gives no reason\n", .{ entry.name, entry.path });
                result.breaches += 1;
            }
            if (was_used) continue;
            try writer.print("tools/rules_check.zig: unreachable_exempt: {s} in {s} is not an app function " ++
                "with an unproven catch unreachable\n", .{ entry.name, entry.path });
            result.breaches += 1;
        }
        assert(result.breaches >= breaches_before);
    }

    /// The line of the first `catch unreachable` in `index`'s own body, not a nested
    /// function's, with no `comptime assert` before it there.
    fn firstUnproven(checker: *const Checker, index: u32) ?u32 {
        const function = checker.functions.items[index];
        const tree = &checker.files.items[function.file].tree;
        assert(function.body_first <= function.body_last);
        var proven = false;
        var token = function.body_first;
        while (token < function.body_last) : (token += 1) {
            const tag = tree.tokenTag(token);
            if (tag != .keyword_comptime and tag != .keyword_catch) continue;
            if (checker.innermostFunction(function.file, token) != index) continue;
            if (tree.tokenTag(token) == .keyword_comptime and isBound(tree, token + 1)) proven = true;
            if (tree.tokenTag(token) != .keyword_catch or tree.tokenTag(token + 1) != .keyword_unreachable) continue;
            if (!proven) return checker.lineOf(function.file, token);
        }
        assert(token == function.body_last);
        return null;
    }

    /// The function or test with the narrowest body around `token` in `file`.
    fn innermostFunction(checker: *const Checker, file: u32, token: Ast.TokenIndex) u32 {
        assert(file < checker.files.items.len);
        var best: u32 = none;
        var width: u32 = none;
        for (checker.functions.items, 0..) |function, index| {
            if (function.file != file or token < function.body_first or token > function.body_last) continue;
            if (function.body_last - function.body_first >= width) continue;
            width = function.body_last - function.body_first;
            best = @intCast(index);
        }
        assert(best != none);
        return best;
    }

    fn resolveCalls(checker: *Checker, caller: u32, function: *Function) !void {
        const tree = &checker.files.items[function.file].tree;
        assert(function.body_first <= function.body_last);
        assert(caller < checker.functions.items.len);
        var token = function.body_first + 1;
        while (token < function.body_last) : (token += 1) {
            if (tree.tokenTag(token) != .identifier) continue;
            switch (tree.tokenTag(token + 1)) {
                .l_paren => {
                    if (tree.tokenTag(token - 1) == .keyword_fn) continue;
                    const callee = checker.resolveCall(function, token) orelse continue;
                    try function.callees.append(checker.arena, callee);
                },
                .comma, .r_paren, .r_brace, .r_bracket, .semicolon => {
                    if (tree.tokenTag(token - 1) == .period) continue;
                    const named = checker.findFunction(function.scope, tree.tokenSlice(token), true) orelse continue;
                    try function.named.append(checker.arena, named);
                },
                else => {},
            }
        }
    }

    /// Sets each function's `parent`: the innermost function of the same file around it.
    fn findParents(checker: *Checker) void {
        const functions = checker.functions.items;
        assert(functions.len <= std.math.maxInt(u32));
        for (functions) |*function| {
            const at = function.body_first;
            for (functions, 0..) |outer, index| {
                if (outer.file != function.file or outer.body_first >= at or outer.body_last <= at) continue;
                if (function.parent != none and functions[function.parent].body_first > outer.body_first) continue;
                function.parent = @intCast(index);
            }
            assert(function.parent == none or functions[function.parent].file == function.file);
        }
    }

    /// The function a call `a.b.c(` names, when it can be followed: `c` alone is looked up
    /// in the caller's containers, innermost first; `a` is a type, an import, or a parameter
    /// of a known type, and `b` a type declared in it.
    fn resolveCall(checker: *const Checker, function: *const Function, name_token: Ast.TokenIndex) ?u32 {
        const tree = &checker.files.items[function.file].tree;
        assert(name_token > function.body_first);
        var first = name_token;
        for (0..chain_max) |_| {
            if (tree.tokenTag(first - 1) != .period or tree.tokenTag(first - 2) != .identifier) break;
            first -= 2;
        } else return null;
        // `x().c(` or `.{ ... }.c(`: what the receiver is isn't known here.
        if (tree.tokenTag(first - 1) == .period) return null;
        const name = tree.tokenSlice(name_token);
        if (first == name_token) return checker.findFunction(function.scope, name, true);
        var scope = checker.receiver(function, tree.tokenSlice(first)) orelse return null;
        var token = first + 2;
        while (token < name_token) : (token += 2) {
            scope = checker.lookup(scope, tree.tokenSlice(token), false) orelse return null;
        }
        assert(token == name_token);
        return checker.findFunction(scope, name, false);
    }

    fn receiver(checker: *const Checker, function: *const Function, name: []const u8) ?u32 {
        assert(name.len > 0);
        assert(function.scope < checker.containers.items.len);
        if (checker.lookup(function.scope, name, true)) |found| return found;
        for (function.parameters) |parameter| {
            if (!std.mem.eql(u8, parameter.name, name)) continue;
            return checker.lookup(function.scope, parameter.type_name, true);
        }
        return null;
    }

    /// The container a type name means in `scope`, looked up outward when `outward`.
    fn lookup(checker: *const Checker, scope_start: u32, name: []const u8, outward: bool) ?u32 {
        assert(scope_start < checker.containers.items.len);
        var scope = scope_start;
        var name_now = name;
        for (0..depth_max) |_| {
            const target = checker.findSymbol(scope, name_now, outward) orelse return null;
            switch (target) {
                .container => |container| return container,
                .file => |path| return checker.rootOf(path),
                .member => |member| {
                    scope = checker.rootOf(member.path) orelse return null;
                    name_now = member.name;
                },
            }
        }
        return null;
    }

    fn findSymbol(checker: *const Checker, scope_start: u32, name: []const u8, outward: bool) ?Target {
        assert(scope_start < checker.containers.items.len);
        var scope = scope_start;
        for (0..depth_max) |_| {
            for (checker.symbols.items) |symbol| {
                if (symbol.scope == scope and std.mem.eql(u8, symbol.name, name)) return symbol.target;
            }
            if (!outward) return null;
            scope = checker.containers.items[scope].parent;
            if (scope == none) return null;
        }
        return null;
    }

    fn findFunction(checker: *const Checker, scope_start: u32, name: []const u8, outward: bool) ?u32 {
        assert(scope_start < checker.containers.items.len);
        var scope = scope_start;
        for (0..depth_max) |_| {
            for (checker.functions.items, 0..) |function, index| {
                if (function.scope == scope and std.mem.eql(u8, function.name, name)) return @intCast(index);
            }
            if (!outward) return null;
            scope = checker.containers.items[scope].parent;
            if (scope == none) return null;
        }
        return null;
    }

    fn rootOf(checker: *const Checker, path: []const u8) ?u32 {
        assert(path.len > 0);
        for (checker.files.items) |file| {
            if (std.mem.eql(u8, file.path, path)) return file.root;
        }
        return null;
    }

    /// Reports every function in a circle of calls, found as strongly connected components
    /// by Tarjan's method, with an explicit stack in place of recursion.
    fn checkCircles(checker: *Checker, writer: *std.Io.Writer, result: *Result) !void {
        const count = checker.functions.items.len;
        const state = try checker.arena.alloc(Visit, count);
        @memset(state, .{});
        const frames = try checker.arena.alloc(Frame, count);
        const stack = try checker.arena.alloc(u32, count);
        var tarjan: Tarjan = .{ .checker = checker, .state = state, .frames = frames, .stack = stack };
        for (0..count) |start| {
            if (state[start].index != none) continue;
            try tarjan.run(@intCast(start), writer, result);
        }
        assert(tarjan.frame_count == 0 and tarjan.stack_count == 0);
        assert(tarjan.counter == count);
    }
};

const Visit = struct {
    index: u32 = none,
    low: u32 = none,
    on_stack: bool = false,
};

const Frame = struct {
    function: u32,
    edge: u32,
};

const Tarjan = struct {
    checker: *Checker,
    state: []Visit,
    frames: []Frame,
    stack: []u32,
    frame_count: u32 = 0,
    stack_count: u32 = 0,
    counter: u32 = 0,

    fn push(tarjan: *Tarjan, function: u32) void {
        assert(tarjan.state[function].index == none);
        assert(tarjan.frame_count < tarjan.frames.len);
        tarjan.state[function] = .{ .index = tarjan.counter, .low = tarjan.counter, .on_stack = true };
        tarjan.counter += 1;
        tarjan.frames[tarjan.frame_count] = .{ .function = function, .edge = 0 };
        tarjan.frame_count += 1;
        tarjan.stack[tarjan.stack_count] = function;
        tarjan.stack_count += 1;
    }

    fn run(tarjan: *Tarjan, start: u32, writer: *std.Io.Writer, result: *Result) !void {
        tarjan.push(start);
        // Each step either follows one edge or finishes one function.
        var edges_total: usize = 0;
        for (tarjan.checker.functions.items) |function| edges_total += function.callees.items.len;
        const steps_max = 2 * tarjan.frames.len + edges_total;
        for (0..steps_max + 1) |_| {
            if (tarjan.frame_count == 0) break;
            const frame = &tarjan.frames[tarjan.frame_count - 1];
            const callees = tarjan.checker.functions.items[frame.function].callees.items;
            if (frame.edge < callees.len) {
                const callee = callees[frame.edge];
                frame.edge += 1;
                if (tarjan.state[callee].index == none) {
                    tarjan.push(callee);
                } else if (tarjan.state[callee].on_stack) {
                    const low = &tarjan.state[frame.function].low;
                    low.* = @min(low.*, tarjan.state[callee].index);
                }
                continue;
            }
            try tarjan.finish(frame.function, writer, result);
        } else unreachable;
        assert(tarjan.frame_count == 0);
    }

    fn finish(tarjan: *Tarjan, function: u32, writer: *std.Io.Writer, result: *Result) !void {
        assert(tarjan.frame_count > 0);
        tarjan.frame_count -= 1;
        const visit = tarjan.state[function];
        if (tarjan.frame_count > 0) {
            const parent = tarjan.frames[tarjan.frame_count - 1].function;
            tarjan.state[parent].low = @min(tarjan.state[parent].low, visit.low);
        }
        if (visit.low != visit.index) return;
        var first = tarjan.stack_count;
        for (0..tarjan.stack_count) |_| {
            first -= 1;
            tarjan.state[tarjan.stack[first]].on_stack = false;
            if (tarjan.stack[first] == function) break;
        } else unreachable;
        const members = tarjan.stack[first..tarjan.stack_count];
        tarjan.stack_count = first;
        const callees = tarjan.checker.functions.items[function].callees.items;
        if (members.len == 1 and std.mem.findScalar(u32, callees, function) == null) return;
        for (members) |member| {
            const reported = tarjan.checker.functions.items[member];
            try writer.print("{s}:{d}: recursion: {s} is in a circle of {d} calling function(s)\n", .{
                tarjan.checker.files.items[reported.file].path, reported.line, reported.name, members.len,
            });
            result.breaches += 1;
        }
        assert(tarjan.stack_count == first);
    }
};

/// The index, in `containers`, of the smallest one whose tokens hold `first` to `last`
/// without being exactly that range; the first container holds the whole file.
fn innermost(containers: []const Container, first: Ast.TokenIndex, last: Ast.TokenIndex) u32 {
    assert(containers.len > 0);
    assert(containers[0].first <= first and last <= containers[0].last);
    var best: u32 = 0;
    for (containers, 0..) |container, index| {
        if (container.first > first or container.last < last) continue;
        if (container.first == first and container.last == last and index != 0) continue;
        const best_span = containers[best].last - containers[best].first;
        if (container.last - container.first <= best_span) best = @intCast(index);
    }
    return best;
}

fn lineStarts(arena: Allocator, source: []const u8) ![]const u32 {
    assert(source.len <= file_bytes_max);
    const count = std.mem.countScalar(u8, source, '\n') + 1;
    const starts = try arena.alloc(u32, count);
    starts[0] = 0;
    var line: usize = 1;
    for (source, 0..) |byte, offset| {
        if (byte != '\n') continue;
        starts[line] = @intCast(offset + 1);
        line += 1;
    }
    assert(line == count);
    return starts;
}

fn countAssertions(tree: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex) u32 {
    assert(first <= last and last < tree.tokens.len);
    var count: u32 = 0;
    var token = first;
    while (token < last) : (token += 1) {
        if (tree.tokenTag(token) != .identifier or tree.tokenTag(token + 1) != .l_paren) continue;
        // `assert`, or a helper of the code's own that asserts, such as `assertOpen`.
        if (std.mem.startsWith(u8, tree.tokenSlice(token), "assert")) count += 1;
    }
    assert(count <= last - first);
    return count;
}

/// Whether `token` starts an assertion of a bound: its argument compares with `<`, `<=`,
/// `>` or `>=`.
fn isBound(tree: *const Ast, token: Ast.TokenIndex) bool {
    assert(token > 0 and token < tree.tokens.len);
    if (!isAssertion(tree, token)) return false;
    var open = token;
    // isAssertion found the paren within `std.debug.assert(`.
    while (tree.tokenTag(open) != .l_paren) : (open += 1) assert(open < token + 5);
    var depth: u32 = 0;
    var compared = false;
    var at = open;
    while (at < tree.tokens.len) : (at += 1) {
        switch (tree.tokenTag(at)) {
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) break;
            },
            .angle_bracket_left, .angle_bracket_left_equal, .angle_bracket_right, .angle_bracket_right_equal => compared = true,
            else => {},
        }
    }
    assert(at > open);
    return compared;
}

/// Whether `token` starts a call of an assertion: `assert(`, `assertFits(` or
/// `std.debug.assert(`.
fn isAssertion(tree: *const Ast, token: Ast.TokenIndex) bool {
    assert(token > 0 and token < tree.tokens.len);
    var name = token;
    if (token + 5 < tree.tokens.len and tree.tokenTag(token) == .identifier and
        std.mem.eql(u8, tree.tokenSlice(token), "std") and tree.tokenTag(token + 2) == .identifier and
        std.mem.eql(u8, tree.tokenSlice(token + 2), "debug"))
    {
        name = token + 4;
    }
    assert(name >= token);
    if (name + 1 >= tree.tokens.len or tree.tokenTag(name) != .identifier) return false;
    return tree.tokenTag(name + 1) == .l_paren and std.mem.startsWith(u8, tree.tokenSlice(name), "assert");
}

/// Each `name: Type` parameter between `fn` and the body, with the last identifier of its
/// type (`self: *const Self` gives Self).
fn parametersOf(arena: Allocator, tree: *const Ast, fn_token: Ast.TokenIndex, body: Ast.TokenIndex) ![]const Parameter {
    assert(fn_token < body);
    assert(tree.tokenTag(fn_token) == .keyword_fn);
    var parameters: std.ArrayList(Parameter) = .empty;
    var token = fn_token;
    var depth: u32 = 0;
    var current: ?Parameter = null;
    while (token < body) : (token += 1) {
        const at_list = depth == 1;
        switch (tree.tokenTag(token)) {
            .l_paren, .l_bracket, .l_brace => depth += 1,
            .r_paren, .r_bracket, .r_brace => {
                if (depth == 0) break;
                depth -= 1;
            },
            else => {},
        }
        const ends = at_list and switch (tree.tokenTag(token)) {
            .comma, .r_paren => true,
            else => false,
        };
        if (ends) {
            if (current) |parameter| try parameters.append(arena, parameter);
            current = null;
            if (depth == 0) break;
            continue;
        }
        switch (tree.tokenTag(token)) {
            .identifier => if (depth == 1) {
                if (tree.tokenTag(token + 1) == .colon and current == null) {
                    current = .{ .name = tree.tokenSlice(token), .type_name = "" };
                } else if (current) |*parameter| parameter.type_name = tree.tokenSlice(token);
            },
            else => {},
        }
    }
    assert(parameters.items.len <= body - fn_token);
    return parameters.items;
}

/// `relative` from `directory`, with `.` and `..` taken out; null if it climbs out of the
/// repository.
fn joinPath(arena: Allocator, directory: []const u8, relative: []const u8) !?[]const u8 {
    assert(relative.len > 0);
    assert(directory.len == 0 or directory[directory.len - 1] != '/');
    const parts = try arena.alloc([]const u8, std.mem.countScalar(u8, directory, '/') +
        std.mem.countScalar(u8, relative, '/') + 2);
    var count: usize = 0;
    for ([_][]const u8{ directory, relative }) |text| {
        var it = std.mem.splitScalar(u8, text, '/');
        while (it.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (!std.mem.eql(u8, part, "..")) {
                parts[count] = part;
                count += 1;
            } else if (count == 0) return null else count -= 1;
        }
    }
    assert(count <= parts.len);
    if (count == 0) return null;
    return try std.mem.join(arena, "/", parts[0..count]);
}

/// Whether `pub` comes before `fn`, perhaps with `inline`, `export` or `extern` between.
fn isPublic(tree: *const Ast, fn_token: Ast.TokenIndex) bool {
    assert(tree.tokenTag(fn_token) == .keyword_fn);
    var token = fn_token;
    for (0..3) |_| {
        if (token == 0) return false;
        token -= 1;
        switch (tree.tokenTag(token)) {
            .keyword_pub => return true,
            .keyword_inline, .keyword_noinline, .keyword_export, .keyword_extern => {},
            else => return false,
        }
    }
    return false;
}

/// Whether a body names `testing`, as std.testing is imported: only test code does.
fn usesTesting(tree: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    assert(first <= last and last < tree.tokens.len);
    var token = first;
    while (token < last) : (token += 1) {
        if (tree.tokenTag(token) != .identifier) continue;
        if (std.mem.eql(u8, tree.tokenSlice(token), "testing")) return true;
    }
    assert(token == last);
    return false;
}

fn insideTest(tree: *const Ast, token: Ast.TokenIndex) bool {
    assert(token < tree.tokens.len);
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        if (tree.nodeTag(node) != .test_decl) continue;
        if (tree.firstToken(node) <= token and token <= tree.lastToken(node)) return true;
    }
    return false;
}

/// Files under src/ that aren't app code, and why.
const not_app = [_]Exempt{
    .{ .path = "src/io/sim.zig", .name = "", .reason = "the simulator's stand-in for the I/O boundary" },
    .{ .path = "src/live/server_differential.zig", .name = "", .reason = "test only: the server's differential test" },
    .{ .path = "src/live/login_world.zig", .name = "", .reason = "test only: the login routes' scripted world" },
};

/// App code is src/, without its tests and stand-ins.
fn isApp(path: []const u8) bool {
    assert(path.len > 0);
    if (!std.mem.startsWith(u8, path, "src/")) return false;
    for (not_app) |entry| {
        if (std.mem.eql(u8, entry.path, path)) return false;
    }
    const base = std.fs.path.basenamePosix(path);
    if (std.mem.endsWith(u8, base, "_test.zig") or std.mem.startsWith(u8, base, "test_")) return false;
    return std.mem.find(u8, base, "stand_in") == null;
}

fn findExempt(exempted: []const Exempt, path: []const u8, name: []const u8) ?usize {
    assert(path.len > 0 and name.len > 0);
    for (exempted, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.path, path) and std.mem.eql(u8, entry.name, name)) return index;
    }
    return null;
}

/// Reads every .zig file under the four directories of `root`, in path order.
fn loadTree(checker: *Checker, io: std.Io, root: []const u8) !void {
    assert(root.len > 0);
    var paths: std.ArrayList([]const u8) = .empty;
    var root_dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer root_dir.close(io);
    for (directories) |directory| {
        var dir = try root_dir.openDir(io, directory, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(checker.arena);
        defer walker.deinit();
        for (0..files_max * 4) |_| {
            const entry = try walker.next(io) orelse break;
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            if (paths.items.len == files_max) return error.TooManyFiles;
            try paths.append(checker.arena, try std.fs.path.join(checker.arena, &.{ directory, entry.path }));
        } else return error.TooManyFiles;
    }
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    for (paths.items) |path| {
        const source = try root_dir.readFileAllocOptions(io, path, checker.arena, .limited(file_bytes_max), .of(u8), 0);
        checker.addFile(path, source) catch |err| {
            std.debug.print("{s}: {t}\n", .{ path, err });
            return err;
        };
    }
    assert(checker.files.items.len == paths.items.len);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn main(init: std.process.Init) u8 {
    const vector = init.minimal.args.vector;
    if (vector.len != 2) {
        std.debug.print("usage: rules_check <repository root>\n", .{});
        return 2;
    }
    const root = std.mem.span(vector[1]);
    assert(root.len > 0);
    const arena = init.arena.allocator();
    var checker: Checker = .{ .arena = arena };
    loadTree(&checker, init.io, root) catch |err| {
        std.debug.print("rules_check: {t}\n", .{err});
        return 1;
    };
    var output: std.Io.Writer.Allocating = .init(arena);
    const result = checker.check(&output.writer, &exempt, one_assertion_max) catch |err| {
        std.debug.print("rules_check: {t}\n", .{err});
        return 1;
    };
    std.debug.print("{s}", .{output.written()});
    assert((result.breaches == 0) == (output.written().len == 0));
    return if (result.breaches == 0) 0 else 1;
}

const Source = struct { path: []const u8, source: []const u8 };

const Checked = struct {
    result: Result,
    output: []const u8,
};

/// Checks `sources` as one tree, in an arena of the caller's.
fn checkSources(arena: Allocator, sources: []const Source, exempted: []const Exempt, limit: u32) !Checked {
    assert(sources.len > 0);
    var checker: Checker = .{ .arena = arena };
    for (sources) |source| try checker.addFile(source.path, try arena.dupeSentinel(u8, source.source, 0));
    var output: std.Io.Writer.Allocating = .init(arena);
    const result = try checker.checkWith(&output.writer, exempted, &.{}, limit);
    assert(checker.files.items.len == sources.len);
    return .{ .result = result, .output = output.written() };
}

/// A function `f` of `lines` lines, `fn` to its closing brace, with `assertions` of them
/// assertions.
fn functionOf(arena: Allocator, lines: u32, assertions: u32) ![]const u8 {
    assert(lines >= 2 and assertions <= lines - 2);
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "const assert = @import(\"std\").debug.assert;\nfn f(a: u32) void {\n");
    for (0..lines - 2) |index| {
        try text.appendSlice(arena, if (index < assertions) "    assert(a > 1);\n" else "    _ = a;\n");
    }
    try text.appendSlice(arena, "}\n");
    return text.items;
}

fn expectOne(checked: Checked, rule: []const u8) !void {
    try std.testing.expectEqual(@as(u32, 1), checked.result.breaches);
    try std.testing.expect(std.mem.find(u8, checked.output, rule) != null);
}

test "length: 70 lines pass, 71 fail" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const passed = try checkSources(a, &.{.{ .path = "tools/x.zig", .source = try functionOf(a, 70, 0) }}, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 0), passed.result.breaches);
    try std.testing.expectEqualStrings("", passed.output);
    const failed = try checkSources(a, &.{.{ .path = "tools/x.zig", .source = try functionOf(a, 71, 0) }}, &.{}, 0);
    try expectOne(failed, "tools/x.zig:2: length: f has 71 lines");
}

test "assertions: 7 lines without one pass, 8 fail, and only in app code" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const seven = try checkSources(a, &.{.{ .path = "src/x.zig", .source = try functionOf(a, 7, 0) }}, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 0), seven.result.breaches);
    const eight = try functionOf(a, 8, 0);
    try expectOne(try checkSources(a, &.{.{ .path = "src/x.zig", .source = eight }}, &.{}, 0), "src/x.zig:2: assertions: f has 8 lines");
    const left_out = [_][]const u8{ "src/x_test.zig", "src/test_x.zig", "src/pg/stand_in_x.zig", "src/io/sim.zig", "fuzz/x.zig", "sim/x.zig", "tools/x.zig" };
    for (left_out) |path| {
        const checked = try checkSources(a, &.{.{ .path = path, .source = eight }}, &.{}, 0);
        try std.testing.expectEqual(@as(u32, 0), checked.result.breaches);
    }
    const in_test = try std.mem.concat(a, u8, &.{ "test \"t\" {\n    const S = struct {\n", eight, "    };\n    _ = S;\n}\n" });
    const tested = try checkSources(a, &.{.{ .path = "src/x.zig", .source = in_test }}, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 0), tested.result.breaches);
}

test "assertions: one assertion counts toward the limit, two don't" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try functionOf(a, 8, 1);
    const at_limit = try checkSources(a, &.{.{ .path = "src/x.zig", .source = one }}, &.{}, 1);
    try std.testing.expectEqual(@as(u32, 0), at_limit.result.breaches);
    try std.testing.expectEqual(@as(u32, 1), at_limit.result.one_assertion);
    try expectOne(try checkSources(a, &.{.{ .path = "src/x.zig", .source = one }}, &.{}, 0), "1 app functions");
    const two = try checkSources(a, &.{.{ .path = "src/x.zig", .source = try functionOf(a, 8, 2) }}, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 0), two.result.breaches);
    try std.testing.expectEqual(@as(u32, 0), two.result.one_assertion);
}

test "assertions: an exempt function passes, an unused entry fails" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listed = [_]Exempt{.{ .path = "src/x.zig", .name = "f", .reason = "test" }};
    const eight = try functionOf(a, 8, 0);
    const passed = try checkSources(a, &.{.{ .path = "src/x.zig", .source = eight }}, &listed, 0);
    try std.testing.expectEqual(@as(u32, 0), passed.result.breaches);
    const asserted = try functionOf(a, 8, 2);
    try expectOne(try checkSources(a, &.{.{ .path = "src/x.zig", .source = asserted }}, &listed, 0), "exempt: f in src/x.zig");
}

test "recursion: a function calling itself fails" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const looped = try checkSources(a, &.{.{ .path = "tools/x.zig", .source = "fn f() void {\n    f();\n}\n" }}, &.{}, 0);
    try expectOne(looped, "tools/x.zig:1: recursion: f is in a circle of 1");
    const plain = try checkSources(a, &.{.{ .path = "tools/x.zig", .source = "fn f() void {\n    g();\n}\nfn g() void {}\n" }}, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 0), plain.result.breaches);
}

test "recursion: a circle through two files fails, a chain passes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first: Source = .{ .path = "tools/a.zig", .source = "const b = @import(\"sub/b.zig\");\npub fn f() void {\n    b.g();\n}\n" };
    const circle: Source = .{ .path = "tools/sub/b.zig", .source = "const a = @import(\"../a.zig\");\npub fn g() void {\n    a.f();\n}\n" };
    const circled = try checkSources(a, &.{ first, circle }, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 2), circled.result.breaches);
    try std.testing.expect(std.mem.find(u8, circled.output, "tools/sub/b.zig:2: recursion: g is in a circle of 2") != null);
    const chain: Source = .{ .path = "tools/sub/b.zig", .source = "const a = @import(\"../a.zig\");\npub fn g() void {\n    a.h();\n}\n" };
    const chained = try checkSources(a, &.{ first, chain }, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 0), chained.result.breaches);
}

test "recursion: methods through self and a type alias, and same names in two types" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const methods =
        \\fn Pool(comptime T: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        fn ask(self: *Self) void { self.next(); }
        \\        fn next(pool: *const Self) void { Self.ask(pool); }
        \\        value: T,
        \\    };
        \\}
    ;
    const circled = try checkSources(a, &.{.{ .path = "tools/x.zig", .source = methods }}, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 2), circled.result.breaches);
    const named =
        \\const A = struct { fn init() void { B.init(); } };
        \\const B = struct { fn init() void { other(); } };
        \\fn other() void {}
    ;
    const passed = try checkSources(a, &.{.{ .path = "tools/x.zig", .source = named }}, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 0), passed.result.breaches);
    const back = try std.mem.concat(a, u8, &.{ named[0 .. named.len - "fn other() void {}".len], "fn other() void { A.init(); }" });
    try std.testing.expectEqual(@as(u32, 3), (try checkSources(a, &.{.{ .path = "tools/x.zig", .source = back }}, &.{}, 0)).result.breaches);
}

test "a function that returns a type is judged by the functions inside it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "fn T() type {\n    return struct {\n");
    for (0..34) |_| try text.appendSlice(a, "        fn g() void {}\n        const x = 1;\n");
    try text.appendSlice(a, "    };\n}\n");
    const passed = try checkSources(a, &.{.{ .path = "src/x.zig", .source = text.items }}, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 0), passed.result.breaches);
    const inner = try functionOf(a, 71, 0);
    const wrapped = try std.mem.concat(a, u8, &.{ "fn T() type {\n    return struct {\n", inner[std.mem.findScalar(u8, inner, '\n').? + 1 ..], "    };\n}\n" });
    const failed = try checkSources(a, &.{.{ .path = "tools/x.zig", .source = wrapped }}, &.{}, 0);
    try expectOne(failed, "tools/x.zig:3: length: f has 71 lines");
}

test "assertions: test code in app files is left out, app code isn't" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eight = try functionOf(a, 8, 0);
    const helper = eight["const assert = @import(\"std\").debug.assert;\n".len..];
    // Only a test calls f, or names it, or f uses std.testing: test code.
    const called = try std.mem.concat(a, u8, &.{ helper, "test \"t\" {\n    f(1);\n}\n" });
    const named = try std.mem.concat(a, u8, &.{ helper, "test \"t\" {\n    run(f);\n}\n" });
    const tester = try std.mem.concat(a, u8, &.{ "fn f(a: u32) void {\n", "    testing.x(a);\n" ++ "    testing.x(a);\n" ++ "    testing.x(a);\n" ++
        "    testing.x(a);\n" ++ "    testing.x(a);\n" ++ "    testing.x(a);\n", "}\n" });
    for ([_][]const u8{ called, named, tester }) |source| {
        const checked = try checkSources(a, &.{.{ .path = "src/x.zig", .source = source }}, &.{}, 0);
        try std.testing.expectEqualStrings("", checked.output);
    }
    // A pub function, or one app code calls too, stays app code.
    const public = try std.mem.concat(a, u8, &.{ "pub ", called });
    const both = try std.mem.concat(a, u8, &.{ called, "fn g() void {\n    f(1);\n}\n" });
    for ([_][]const u8{ public, both }) |source| {
        const checked = try checkSources(a, &.{.{ .path = "src/x.zig", .source = source }}, &.{}, 0);
        try expectOne(checked, "assertions: f has 8 lines");
    }
}

test "assertions: a helper whose name starts with assert counts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try std.mem.concat(a, u8, &.{ "pub fn f(s: *S) void {\n    s.assertOpen();\n", "    s.x();\n    s.x();\n    s.x();\n    s.x();\n    s.x();\n", "}\n" });
    const checked = try checkSources(a, &.{.{ .path = "src/x.zig", .source = source }}, &.{}, 1);
    try std.testing.expectEqual(@as(u32, 0), checked.result.breaches);
    try std.testing.expectEqual(@as(u32, 1), checked.result.one_assertion);
}

test "assertions: a function inside a test-only one is test code, one app code names isn't" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eight = try functionOf(a, 8, 0);
    const inner = eight["const assert = @import(\"std\").debug.assert;\n".len..];
    const nested = try std.mem.concat(a, u8, &.{ "fn outer() type {\n    return struct {\n", inner, "    };\n}\ntest \"t\" {\n    _ = outer();\n}\n" });
    const passed = try checkSources(a, &.{.{ .path = "src/x.zig", .source = nested }}, &.{}, 0);
    try std.testing.expectEqualStrings("", passed.output);
    // App code calls f through a receiver the checker can't follow, a test calls it plainly.
    const unresolved = try std.mem.concat(a, u8, &.{ inner, "test \"t\" {\n    f(1);\n}\npub fn g(s: anytype) void {\n    s.f(1);\n}\n" });
    try expectOne(try checkSources(a, &.{.{ .path = "src/x.zig", .source = unresolved }}, &.{}, 0), "assertions: f has 8 lines");
}

/// An app function `f` that writes into a 4-byte buffer, with `proof` before the write.
fn unreachableOf(arena: Allocator, proof: []const u8) ![]const u8 {
    assert(proof.len < 128);
    return std.mem.concat(arena, u8, &.{
        "const std = @import(\"std\");\nconst assert = std.debug.assert;\npub fn f(b: *[4]u8, x: u8) []u8 {\n",
        "    assert(x > 0);\n    assert(b.len > 0);\n",
        proof,
        "    return std.fmt.bufPrint(b, \"{d}\", .{x}) catch unreachable;\n}\n",
    });
}

fn checkUnproven(arena: Allocator, source: []const u8, unproven: []const Exempt) !Checked {
    assert(source.len > 0);
    var checker: Checker = .{ .arena = arena };
    try checker.addFile("src/x.zig", try arena.dupeSentinel(u8, source, 0));
    var output: std.Io.Writer.Allocating = .init(arena);
    const result = try checker.checkWith(&output.writer, &.{}, unproven, 0);
    return .{ .result = result, .output = output.written() };
}

test "unreachable: a comptime bound before it passes, none fails and says how to prove one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const proven = try checkUnproven(a, try unreachableOf(a, "    comptime assert(3 <= 4);\n"), &.{});
    try std.testing.expectEqualStrings("", proven.output);
    const qualified = try checkUnproven(a, try unreachableOf(a, "    comptime std.debug.assert(3 <= 4);\n"), &.{});
    try std.testing.expectEqualStrings("", qualified.output);
    const unproven = try checkUnproven(a, try unreachableOf(a, ""), &.{});
    try expectOne(unproven, "src/x.zig:6: unreachable: f has a catch unreachable without a proof");
    try std.testing.expect(std.mem.find(u8, unproven.output, "comptime assert(<longest output> <= <buffer length>);") != null);
    try std.testing.expect(std.mem.find(u8, unproven.output, "named error") != null);
}

test "unreachable: a runtime or comparison-free assertion is no proof" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "    assert(x <= 4);\n", "    comptime assert(true);\n", "    comptime assert(4 == 4);\n" }) |proof| {
        try expectOne(try checkUnproven(a, try unreachableOf(a, proof), &.{}), "unreachable: f has");
    }
    // A proof after the catch doesn't count either.
    const after = "const std = @import(\"std\");\nconst assert = std.debug.assert;\npub fn f(b: *[4]u8) void {\n" ++
        "    _ = std.fmt.bufPrint(b, \"x\", .{}) catch unreachable;\n    comptime assert(1 <= 4);\n}\n";
    try expectOne(try checkUnproven(a, after, &.{}), "src/x.zig:4: unreachable");
}

test "unreachable: tests, tools, outside functions and other functions' proofs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bare = try unreachableOf(a, "");
    const in_test = try std.mem.concat(a, u8, &.{ "test \"t\" {\n    var b: [4]u8 = undefined;\n", "    _ = @import(\"std\").fmt.bufPrint(&b, \"x\", .{}) catch unreachable;\n}\n" });
    const top = "const std = @import(\"std\");\nconst x = std.fmt.parseInt(u8, \"7\", 10) catch unreachable;\n";
    for ([_][]const u8{ in_test, top }) |source| {
        try std.testing.expectEqualStrings("", (try checkUnproven(a, source, &.{})).output);
    }
    var tools: Checker = .{ .arena = a };
    try tools.addFile("tools/x.zig", try a.dupeSentinel(u8, bare, 0));
    var output: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectEqual(@as(u32, 0), (try tools.checkWith(&output.writer, &.{}, &.{}, 0)).breaches);
    // A nested function's proof doesn't prove its parent's write.
    const nested = "const std = @import(\"std\");\nconst assert = std.debug.assert;\npub fn f(b: *[4]u8) type {\n" ++
        "    _ = std.fmt.bufPrint(b, \"x\", .{}) catch unreachable;\n    return struct {\n        fn g() void {\n" ++
        "            comptime assert(1 <= 4);\n        }\n    };\n}\npub fn h(b: *[4]u8) void {\n    const S = struct {\n" ++
        "        fn g() void {\n            comptime assert(1 <= 4);\n        }\n    };\n    _ = S;\n" ++
        "    _ = std.fmt.bufPrint(b, \"x\", .{}) catch unreachable;\n}\n";
    const checked = try checkUnproven(a, nested, &.{});
    try std.testing.expect(std.mem.find(u8, checked.output, "src/x.zig:18: unreachable: h has") != null);
    try std.testing.expect(std.mem.find(u8, checked.output, "unreachable: g has") == null);
}

test "unreachable: an exempt function passes, an unused entry fails" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listed = [_]Exempt{.{ .path = "src/x.zig", .name = "f", .reason = "test" }};
    try std.testing.expectEqualStrings("", (try checkUnproven(a, try unreachableOf(a, ""), &listed)).output);
    const proven = try unreachableOf(a, "    comptime assert(3 <= 4);\n");
    try expectOne(try checkUnproven(a, proven, &listed), "unreachable_exempt: f in src/x.zig");
    const silent = [_]Exempt{.{ .path = "src/x.zig", .name = "f", .reason = "" }};
    try expectOne(try checkUnproven(a, try unreachableOf(a, ""), &silent), "unreachable_exempt: f in src/x.zig gives no reason");
}
