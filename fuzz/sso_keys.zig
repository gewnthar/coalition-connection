//! Fuzz target for EVE's key set and its cache (`cc.sso.keys`).
//!
//! Each iteration writes a key set from a drawn plan, wraps it in a reply framed by its
//! length, by chunks or by the close, and hands it to a long-lived `Cache` through the
//! fetch it would come back from. A model that knows the plan says what must happen:
//!
//!   - keys: usable RS256 keys with IDs of 1 to 64 bytes, some escaped, `alg` and `use`
//!     there or not; and keys to skip: another `kty` or none, another `alg` or `use`, no
//!     or a too-long `kid`, no, short or too-long `n`, no or a bad `e`, or a member this
//!     reader uses given a number, null, bool, array or object. Each key gets unknown
//!     members of any type, nested up to the reader's depth limit, in drawn order;
//!   - the set: walking the keys in order, a usable key whose ID is held already is
//!     KeyIdRepeated and a fifth usable key KeySetTooLarge; no usable key is KeySetEmpty;
//!   - at most one fault: invalid UTF-8, no `keys`, `keys` not an array or given twice,
//!     an element not an object, a read member repeated, a value nested past the depth
//!     limit, text after the set (each KeySetInvalid), a status but 200 (StatusRefused),
//!     or a length one off (BodyMalformed).
//!
//! A set that loads must replace every key, in order, and add its skipped keys to the
//! count; a refused one must keep every key held and name its error. Some fetches fail
//! instead and must keep the keys too. After a load, EVE's test token is checked: taken
//! when its key is held with its modulus, SignatureInvalid under the other modulus, and
//! KeyUnknown (asking for a fetch) when not held. Some sets are mutated by one byte and
//! read alone: refused, or at most `keys_max` keys with distinct IDs.
//!
//! The run fails with `error.LimitMissed` unless every fault, every kind of skipped key,
//! each outcome, the deepest nesting, every framing and every token outcome came up.
//! Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const keys = cc.sso.keys;
const jwt = cc.sso.jwt;
const vectors = cc.sso.jwt_vectors;
const depth_max = cc.sso.json.depth_max;
const keys_max = keys.keys_max;
const id_max = jwt.key_id_size_max;

pub const Error = error{ Mismatch, LimitMissed };

const text_size: u32 = keys.reply_size_max;
/// Keys written in one set: past `keys_max`, so a set can hold too many.
const set_keys_max: u32 = keys_max + 3;
const id_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.";
const status_lines = [_][]const u8{ "HTTP/1.1 503 Service Unavailable", "HTTP/1.1 404 Not Found", "HTTP/1.1 201 Created", "HTTP/1.0 301 Moved" };

comptime {
    assert(keys_max == 4);
    assert(id_max < 255);
    // A set's worst case: seven keys of a modulus, an ID and nested extras each.
    assert(set_keys_max * (2 * 350 + id_max * 6 + 4 * depth_max * 8) + 1024 < text_size);
}

const KeyKind = enum(u8) {
    usable,
    kty_other,
    kty_missing,
    alg_other,
    use_other,
    kid_missing,
    kid_long,
    n_missing,
    n_short,
    n_long,
    e_missing,
    e_bad,
    not_string,
};
const key_kind_count = @typeInfo(KeyKind).@"enum".field_names.len;

const SetFault = enum(u8) {
    none,
    bad_utf8,
    no_keys,
    keys_not_array,
    keys_twice,
    element_not_object,
    member_repeated,
    too_deep,
    trailing,
    status,
    length_off,
};
const set_fault_count = @typeInfo(SetFault).@"enum".field_names.len;

const Framing = enum(u8) { length, chunked, to_close };
const framing_count = @typeInfo(Framing).@"enum".field_names.len;

const Buf = struct {
    bytes: [text_size]u8 = undefined,
    len: u32 = 0,

    fn put(buf: *Buf, text: []const u8) void {
        assert(text.len <= text_size - buf.len);
        @memcpy(buf.bytes[buf.len..][0..text.len], text);
        buf.len += @intCast(text.len);
        assert(buf.len <= text_size);
    }

    fn slice(buf: *const Buf) []const u8 {
        assert(buf.len <= text_size);
        return buf.bytes[0..buf.len];
    }
};

const Key = struct {
    kind: KeyKind,
    id: [id_max + 1]u8 = undefined,
    id_len: u8 = 0,
    /// Under `vectors.modulus`, else `vectors.modulus_other`.
    first_modulus: bool = true,

    fn idSlice(key: *const Key) []const u8 {
        assert(key.id_len <= id_max + 1);
        assert(key.id_len > 0);
        return key.id[0..key.id_len];
    }
};

const Plan = struct {
    fault: SetFault,
    keys: [set_keys_max]Key = undefined,
    count: u32 = 0,
    /// The key that gets a repeated member, the element that isn't an object, or the
    /// place of the too-deep value (`count` puts it among the set's own members).
    fault_at: u32 = 0,
    deepest: bool = false,
};

/// What the model says the set loads to: the error, or the usable keys' indexes.
const Outcome = struct {
    err: ?keys.LoadError = null,
    usable: [keys_max]u32 = undefined,
    usable_count: u32 = 0,
    skipped: u32 = 0,
};

const Counts = struct {
    iterations: u32 = 0,
    faults: [set_fault_count]u32 = @splat(0),
    skipped: [key_kind_count]u32 = @splat(0),
    loaded: [framing_count]u32 = @splat(0),
    empty: u32 = 0,
    too_large: u32 = 0,
    repeated: u32 = 0,
    deepest: u32 = 0,
    fetch_failed: u32 = 0,
    token_taken: u32 = 0,
    token_signature: u32 = 0,
    token_unknown: u32 = 0,
    mutated_taken: u32 = 0,
    mutated_refused: u32 = 0,
};

fn pick(random: std.Random, comptime options: []const []const u8) []const u8 {
    comptime assert(options.len > 0);
    const index = random.uintLessThan(u32, options.len);
    assert(index < options.len);
    return options[index];
}

/// A fresh ID not used by any key before `plan.count`, or a held one for a repeat.
fn drawId(random: std.Random, plan: *const Plan, key: *Key) void {
    assert(plan.count < set_keys_max);
    const long = key.kind == .kid_long;
    var tries: u32 = 0;
    while (tries < 64) : (tries += 1) {
        if (!long and random.uintLessThan(u32, 4) == 0) {
            @memcpy(key.id[0..vectors.key_id.len], vectors.key_id);
            key.id_len = vectors.key_id.len;
        } else {
            const len: u8 = if (long) id_max + 1 else if (random.uintLessThan(u32, 8) == 0) id_max else random.intRangeAtMost(u8, 1, 12);
            for (key.id[0..len]) |*byte| byte.* = id_alphabet[random.uintLessThan(usize, id_alphabet.len)];
            key.id_len = len;
        }
        const taken = for (plan.keys[0..plan.count]) |*other| {
            if (other.id_len > 0 and std.mem.eql(u8, other.idSlice(), key.idSlice())) break true;
        } else false;
        if (!taken) return;
    }
    unreachable;
}

/// The index of the `nth` usable key drawn so far.
fn usableAt(plan: *const Plan, nth: u32) u32 {
    assert(nth < plan.count);
    var seen: u32 = 0;
    for (plan.keys[0..plan.count], 0..) |*key, index| {
        if (key.kind != .usable) continue;
        if (seen == nth) return @intCast(index);
        seen += 1;
    }
    unreachable;
}

/// Draws the keys. A fault the reader meets after the key array (or inside it) gets a set
/// the walk takes, so the fault alone decides the outcome.
fn drawKeys(random: std.Random, plan: *Plan) void {
    assert(plan.count == 0);
    const walk_ok = switch (plan.fault) {
        .none, .bad_utf8, .status, .length_off => false,
        else => true,
    };
    const count = if (walk_ok) random.intRangeAtMost(u32, 1, set_keys_max) else random.uintAtMost(u32, set_keys_max);
    var usable: u32 = 0;
    while (plan.count < count) {
        var key: Key = .{ .kind = .usable, .first_modulus = random.uintLessThan(u32, 4) != 0 };
        const want_usable = if (walk_ok) usable == 0 or (usable < keys_max and random.boolean()) else random.uintLessThan(u32, 20) < 11;
        if (!want_usable) key.kind = @fromBackingInt(@intCast(random.intRangeAtMost(u8, 1, key_kind_count - 1)));
        const repeat = !walk_ok and key.kind == .usable and usable > 0 and random.uintLessThan(u32, 10) == 0;
        if (repeat) {
            const held = &plan.keys[usableAt(plan, random.uintLessThan(u32, usable))];
            key.id = held.id;
            key.id_len = held.id_len;
        } else if (key.kind != .kid_missing) {
            drawId(random, plan, &key);
        }
        if (key.kind == .usable) usable += 1;
        plan.keys[plan.count] = key;
        plan.count += 1;
    }
    assert(plan.count == count);
    assert(!walk_ok or (usable > 0 and usable <= keys_max));
}

/// The model's walk: keys in order, as `keyArray` and `parseKeySet` take them.
fn model(plan: *const Plan) Outcome {
    var outcome: Outcome = .{};
    switch (plan.fault) {
        .none => {},
        .status => return .{ .err = error.StatusRefused },
        .length_off => return .{ .err = error.BodyMalformed },
        else => return .{ .err = error.KeySetInvalid },
    }
    for (plan.keys[0..plan.count], 0..) |*key, index| {
        if (key.kind != .usable) {
            outcome.skipped += 1;
            continue;
        }
        for (outcome.usable[0..outcome.usable_count]) |held| {
            if (std.mem.eql(u8, plan.keys[held].idSlice(), key.idSlice())) return .{ .err = error.KeyIdRepeated };
        }
        if (outcome.usable_count == keys_max) return .{ .err = error.KeySetTooLarge };
        outcome.usable[outcome.usable_count] = @intCast(index);
        outcome.usable_count += 1;
    }
    if (outcome.usable_count == 0) return .{ .err = error.KeySetEmpty };
    assert(outcome.usable_count <= keys_max);
    return outcome;
}

/// A value nested `depth` containers deep, arrays and objects mixed.
fn writeNested(random: std.Random, out: *Buf, depth: u32) void {
    assert(depth <= depth_max + 1);
    const start = out.len;
    var objects: [depth_max + 1]bool = undefined;
    var level: u32 = 0;
    while (level < depth) : (level += 1) {
        objects[level] = random.boolean();
        out.put(if (objects[level]) "{\"a\":" else "[");
    }
    // "[]" and "{}" open one container more.
    out.put(pick(random, &.{ "1", "\"s\"", "null", "true", "-2.5e3", "[]", "{}" }));
    while (level > 0) {
        level -= 1;
        out.put(if (objects[level]) "}" else "]");
    }
    assert(out.len > start);
}

/// An unknown member: a name the reader ignores, then any value.
fn writeExtra(random: std.Random, out: *Buf, plan: *Plan, deep: bool) void {
    const start = out.len;
    out.put(pick(random, &.{ "\"x5t\":", "\"crv\":", "\"SkipUnresolvedJsonWebKeys\":", "\"\":", "\"kidd\":", "\"a_member_name_past_sixteen\":" }));
    if (deep) {
        // Past the limit: one container more than `skip` opens.
        writeNested(random, out, depth_max + 1);
    } else if (random.uintLessThan(u32, 32) == 0) {
        // The deepest a skipped value may go, with a scalar inside.
        var level: u32 = 0;
        while (level < depth_max) : (level += 1) out.put("[");
        out.put("1");
        while (level > 0) : (level -= 1) out.put("]");
        plan.deepest = true;
    } else {
        writeNested(random, out, random.uintAtMost(u32, 3));
    }
    assert(out.len > start);
}

/// A non-string value for a member the reader uses.
fn writeNotString(random: std.Random, out: *Buf) void {
    const start = out.len;
    out.put(pick(random, &.{ "7", "null", "true", "false", "[]", "{\"a\":1}", "[\"RSA\"]", "-0.5" }));
    assert(out.len > start);
}

/// A string member's value: `"text"`, with some bytes escaped.
fn writeString(random: std.Random, out: *Buf, text: []const u8, escapes: bool) void {
    const start = out.len;
    out.put("\"");
    for (text) |byte| {
        if (escapes and random.uintLessThan(u32, 8) == 0) {
            var escaped: [6]u8 = undefined;
            out.put(std.fmt.bufPrint(&escaped, "\\u{x:0>4}", .{byte}) catch unreachable);
        } else {
            out.put(&.{byte});
        }
    }
    out.put("\"");
    assert(out.len >= start + 2 + text.len);
}

const Member = enum(u8) { kty, alg, use, kid, n, e, extra, repeat, deep };
const members_max: u32 = 10;

/// The members a key's kind writes, in a drawn order.
fn keyMembers(random: std.Random, plan: *const Plan, index: u32, list: *[members_max]Member) u32 {
    const key = &plan.keys[index];
    var count: u32 = 0;
    const all = [_]Member{ .kty, .alg, .use, .kid, .n, .e };
    for (all) |member| {
        const present = switch (member) {
            .kty => key.kind != .kty_missing,
            .alg => key.kind == .alg_other or random.boolean(),
            .use => key.kind == .use_other or random.boolean(),
            .kid => key.kind != .kid_missing,
            .n => key.kind != .n_missing,
            .e => key.kind != .e_missing,
            else => unreachable,
        };
        if (present) {
            list[count] = member;
            count += 1;
        }
    }
    const extras = random.uintAtMost(u32, 2);
    var extra: u32 = 0;
    while (extra < extras) : (extra += 1) {
        list[count] = .extra;
        count += 1;
    }
    if (plan.fault == .member_repeated and plan.fault_at == index) {
        list[count] = .repeat;
        count += 1;
    }
    if (plan.fault == .too_deep and plan.fault_at == index) {
        list[count] = .deep;
        count += 1;
    }
    random.shuffle(Member, list[0..count]);
    assert(count <= members_max);
    return count;
}

/// The member a `.repeat` writes again: one the key has.
fn repeatedMember(key: *const Key) Member {
    assert(key.kind != .e_missing or key.kind != .n_missing);
    return if (key.kind == .e_missing) .n else .e;
}

fn writeMember(random: std.Random, out: *Buf, plan: *Plan, key: *const Key, member: Member, not_string: ?Member) void {
    const start = out.len;
    const name = switch (member) {
        .repeat => @tagName(repeatedMember(key)),
        .extra, .deep => "",
        else => @tagName(member),
    };
    if (name.len > 0) {
        out.put("\"");
        out.put(name);
        out.put("\":");
    }
    if (member == not_string or (member == .repeat and random.boolean())) return writeNotString(random, out);
    const m = vectors.modulus;
    const modulus = if (key.first_modulus) m else vectors.modulus_other;
    switch (member) {
        .kty => writeString(random, out, if (key.kind == .kty_other) pick(random, &.{ "EC", "oct", "rsa", "RSA " }) else "RSA", false),
        .alg => writeString(random, out, if (key.kind == .alg_other) pick(random, &.{ "RS512", "ES256", "none", "rs256" }) else jwt.algorithm, false),
        .use => writeString(random, out, if (key.kind == .use_other) pick(random, &.{ "enc", "SIG", "" }) else "sig", false),
        .kid => writeString(random, out, key.idSlice(), true),
        .n => writeString(random, out, switch (key.kind) {
            .n_short => pick(random, &.{ m[0 .. m.len - 4], "AQAB", "" }),
            .n_long => m ++ "AAAA",
            else => modulus,
        }, false),
        .e, .repeat => writeString(random, out, if (key.kind == .e_bad and member == .e) pick(random, &.{ "AAAA", "", "AQABAQAB", "AA" }) else vectors.exponent, false),
        .extra => writeExtra(random, out, plan, false),
        .deep => writeExtra(random, out, plan, true),
    }
    assert(out.len > start);
}

fn writeKey(random: std.Random, out: *Buf, plan: *Plan, index: u32) void {
    assert(index < plan.count);
    const start = out.len;
    const key = plan.keys[index];
    var list: [members_max]Member = undefined;
    const count = keyMembers(random, plan, index, &list);
    // A member this reader uses, given a value that isn't a string.
    var not_string: ?Member = null;
    if (key.kind == .not_string) {
        // kty, kid, n and e are always there for this kind.
        const choices = [_]Member{ .kty, .alg, .use, .kid, .n, .e };
        var tries: u32 = 0;
        while (tries < 64 and not_string == null) : (tries += 1) {
            const choice = choices[random.uintLessThan(usize, choices.len)];
            if (std.mem.findScalar(Member, list[0..count], choice) != null) not_string = choice;
        }
        assert(not_string != null);
    }
    out.put("{");
    for (list[0..count], 0..) |member, at| {
        if (at > 0) out.put(pick(random, &.{ ",", ",", ", ", ",\n " }));
        writeMember(random, out, plan, &key, member, not_string);
    }
    out.put("}");
    assert(out.len >= start + 2);
}

fn writeKeyArray(random: std.Random, out: *Buf, plan: *Plan) void {
    const start = out.len;
    out.put("\"keys\":");
    if (plan.fault == .keys_not_array) return out.put(pick(random, &.{ "{}", "\"x\"", "1", "null" }));
    out.put("[");
    var index: u32 = 0;
    var written: u32 = 0;
    while (index <= plan.count) : (index += 1) {
        if (plan.fault == .element_not_object and plan.fault_at == index) {
            if (written > 0) out.put(",");
            out.put(pick(random, &.{ "1", "\"key\"", "[]", "null" }));
            written += 1;
        }
        if (index == plan.count) break;
        if (written > 0) out.put(pick(random, &.{ ",", ", ", "\n,\t" }));
        writeKey(random, out, plan, index);
        written += 1;
    }
    out.put("]");
    assert(out.len > start + "\"keys\":[]".len - 1);
}

/// The set's JSON: its own unknown members around `keys`, as the fault shapes it.
fn writeSet(random: std.Random, out: *Buf, plan: *Plan) void {
    assert(out.len == 0);
    const extras = random.uintAtMost(u32, 3);
    const deep_top = plan.fault == .too_deep and plan.fault_at == plan.count;
    const members = extras + @intFromBool(deep_top) + @as(u32, if (plan.fault == .no_keys) 0 else if (plan.fault == .keys_twice) 2 else 1);
    const keys_at = random.uintAtMost(u32, members -| @as(u32, if (plan.fault == .keys_twice) 2 else 1));
    out.put("{");
    var index: u32 = 0;
    var extra: u32 = 0;
    while (index < members) : (index += 1) {
        if (index > 0) out.put(pick(random, &.{ ",", ", ", ",\r\n" }));
        const is_keys = plan.fault != .no_keys and (index == keys_at or (plan.fault == .keys_twice and index == keys_at + 1));
        if (is_keys) {
            writeKeyArray(random, out, plan);
        } else {
            writeExtra(random, out, plan, deep_top and extra == 0);
            extra += 1;
        }
    }
    out.put("}");
    if (plan.fault == .trailing) out.put(pick(random, &.{ " x", "{}", ",", "]" }));
    if (plan.fault == .bad_utf8) {
        assert(out.len < text_size);
        const at = random.uintAtMost(u32, out.len);
        std.mem.copyBackwards(u8, out.bytes[at + 1 .. out.len + 1], out.bytes[at..out.len]);
        out.bytes[at] = 0xff;
        out.len += 1;
    }
    assert(out.len >= 2);
}

/// `json` as a reply: status, framing and body as the plan says.
fn writeReply(random: std.Random, out: *Buf, plan: *const Plan, json: []const u8) Framing {
    assert(out.len == 0);
    const framing: Framing = if (plan.fault == .length_off) .length else random.enumValue(Framing);
    out.put(if (plan.fault == .status) pick(random, &status_lines) else "HTTP/1.1 200 OK");
    out.put("\r\nContent-Type: application/json\r\n");
    var text: [48]u8 = undefined;
    switch (framing) {
        .length => {
            var length: u32 = @intCast(json.len);
            if (plan.fault == .length_off) length = if (random.boolean()) length + 1 else length - 1;
            out.put(std.fmt.bufPrint(&text, "Content-Length: {d}\r\n\r\n", .{length}) catch unreachable);
            out.put(json);
        },
        .chunked => {
            out.put("Transfer-Encoding: chunked\r\n\r\n");
            var at: u32 = 0;
            var chunks: u32 = 0;
            while (at < json.len) : (chunks += 1) {
                assert(chunks < json.len);
                const size: u32 = @min(@as(u32, @intCast(json.len)) - at, random.intRangeAtMost(u32, 1, 512));
                out.put(std.fmt.bufPrint(&text, "{x}\r\n", .{size}) catch unreachable);
                out.put(json[at..][0..size]);
                out.put("\r\n");
                at += size;
            }
            out.put("0\r\n\r\n");
        },
        .to_close => {
            out.put("\r\n");
            out.put(json);
        },
    }
    assert(out.len > json.len);
    return framing;
}

const State = struct {
    cache: keys.Cache = .{},
    now: u64 = 0,
};

/// One fetch through the cache, ending with `result` (a reply's length or the pool's error).
fn fetch(state: *State, result: cc.net.tls.FetchError!u32) void {
    const cache = &state.cache;
    // A token named a key not held: the cache wants a fetch once the interval passes.
    if (!cache.fetchDue(state.now)) cache.wanted = true;
    state.now += keys.fetch_interval_ns;
    assert(cache.fetchDue(state.now));
    cache.fetchStarted(state.now);
    cache.fetchEnded(result);
    assert(!cache.fetching);
}

/// The IDs held, to show a refused reply keeps them.
const Held = struct {
    ids: [keys_max][id_max]u8 = undefined,
    lens: [keys_max]u8 = @splat(0),
    count: u8 = 0,

    fn of(cache: *const keys.Cache) Held {
        assert(cache.count <= keys_max);
        var held: Held = .{ .count = cache.count };
        for (cache.keys[0..cache.count], 0..) |*key, index| {
            const id = key.idSlice();
            @memcpy(held.ids[index][0..id.len], id);
            held.lens[index] = @intCast(id.len);
        }
        assert(held.count == cache.count);
        return held;
    }

    fn same(held: *const Held, cache: *const keys.Cache) bool {
        assert(held.count <= keys_max);
        if (held.count != cache.count) return false;
        for (cache.keys[0..cache.count], 0..) |*key, index| {
            if (!std.mem.eql(u8, key.idSlice(), held.ids[index][0..held.lens[index]])) return false;
        }
        return true;
    }
};

/// A reply delivered through the fetch: loaded as the model says, or refused keeping
/// every key held.
fn checkLoad(state: *State, plan: *const Plan, outcome: *const Outcome, text: []const u8) Error!void {
    assert(text.len <= text_size);
    const cache = &state.cache;
    const before = Held.of(cache);
    const counts_before = cache.counts;
    @memcpy(cache.reply[0..text.len], text);
    fetch(state, @intCast(text.len));
    if (outcome.err) |want| {
        const last = cache.last_error orelse return error.Mismatch;
        if (last != want) return error.Mismatch;
        if (!before.same(cache) or !cache.wanted) return error.Mismatch;
        if (cache.counts.refused != counts_before.refused + 1) return error.Mismatch;
        return;
    }
    if (cache.last_error != null or cache.wanted) return error.Mismatch;
    if (cache.count != outcome.usable_count) return error.Mismatch;
    for (outcome.usable[0..outcome.usable_count], 0..) |index, slot| {
        if (!std.mem.eql(u8, cache.keys[slot].idSlice(), plan.keys[index].idSlice())) return error.Mismatch;
    }
    if (cache.counts.loads != counts_before.loads + 1) return error.Mismatch;
    if (cache.counts.skipped != counts_before.skipped + outcome.skipped) return error.Mismatch;
}

/// EVE's test token against the keys just loaded.
fn checkToken(state: *State, plan: *const Plan, outcome: *const Outcome, counts: *Counts) Error!void {
    assert(outcome.err == null);
    assert(state.cache.count == outcome.usable_count);
    var first_modulus: ?bool = null;
    for (outcome.usable[0..outcome.usable_count]) |index| {
        if (std.mem.eql(u8, plan.keys[index].idSlice(), vectors.key_id)) first_modulus = plan.keys[index].first_modulus;
    }
    var character: jwt.Character = undefined;
    const result = state.cache.verify(vectors.valid, vectors.client_id, vectors.now, &character);
    const held = first_modulus orelse {
        if (result) |_| return error.Mismatch else |err| if (err != error.KeyUnknown) return error.Mismatch;
        if (!state.cache.wanted) return error.Mismatch;
        counts.token_unknown += 1;
        return;
    };
    if (held) {
        result catch return error.Mismatch;
        if (character.id == 0) return error.Mismatch;
        counts.token_taken += 1;
    } else {
        if (result) |_| return error.Mismatch else |err| if (err != error.SignatureInvalid) return error.Mismatch;
        counts.token_signature += 1;
    }
}

/// A set changed by one byte and read alone: refused, or keys the cache could hold.
fn checkMutated(random: std.Random, json: *const Buf, counts: *Counts) Error!void {
    assert(json.len > 0 and json.len < text_size);
    var text: Buf = .{};
    text.put(json.slice());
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
    var out: [keys_max]jwt.Key = undefined;
    const set = keys.parseKeySet(text.slice(), &out) catch {
        counts.mutated_refused += 1;
        return;
    };
    if (set.count == 0 or set.count > keys_max) return error.Mismatch;
    for (out[0..set.count], 0..) |*key, index| {
        for (out[0..index]) |*other| {
            if (std.mem.eql(u8, key.idSlice(), other.idSlice())) return error.Mismatch;
        }
    }
    counts.mutated_taken += 1;
}

const fetch_errors = [_]cc.net.tls.FetchError{
    error.LookupFailed,     error.ConnectFailed,    error.Timeout, error.HandshakeFailed,
    error.ConnectionFailed, error.ResponseTooLarge, error.Stopped, error.SystemResources,
};

/// A fetch the pool failed: every key held stays, and the cache asks again.
fn checkFetchFailed(random: std.Random, state: *State, counts: *Counts) Error!void {
    const before = Held.of(&state.cache);
    const failed = state.cache.counts.fetch_failed;
    fetch(state, fetch_errors[random.uintLessThan(usize, fetch_errors.len)]);
    if (!before.same(&state.cache) or !state.cache.wanted) return error.Mismatch;
    if (state.cache.counts.fetch_failed != failed + 1) return error.Mismatch;
    counts.fetch_failed += 1;
    assert(!state.cache.fetching);
}

fn drawPlan(random: std.Random, plan: *Plan) void {
    assert(plan.count == 0);
    drawKeys(random, plan);
    plan.fault_at = switch (plan.fault) {
        .member_repeated => random.uintLessThan(u32, plan.count),
        .element_not_object, .too_deep => random.uintAtMost(u32, plan.count),
        else => 0,
    };
    assert(plan.fault != .member_repeated or plan.fault_at < plan.count);
}

fn countOutcome(plan: *const Plan, outcome: *const Outcome, framing: Framing, counts: *Counts) void {
    assert(outcome.usable_count <= keys_max);
    counts.faults[@backingInt(plan.fault)] += 1;
    const err = outcome.err orelse {
        counts.loaded[@backingInt(framing)] += 1;
        if (plan.deepest) counts.deepest += 1;
        for (plan.keys[0..plan.count]) |*key| counts.skipped[@backingInt(key.kind)] += 1;
        return;
    };
    if (err == error.KeySetEmpty) counts.empty += 1;
    if (err == error.KeySetTooLarge) counts.too_large += 1;
    if (err == error.KeyIdRepeated) counts.repeated += 1;
}

fn step(random: std.Random, state: *State, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    if (random.uintLessThan(u32, 32) == 0) return checkFetchFailed(random, state, counts);
    const fault: SetFault = if (random.uintLessThan(u32, 3) == 0) .none else random.enumValue(SetFault);
    var plan: Plan = .{ .fault = fault };
    drawPlan(random, &plan);
    var json: Buf = .{};
    writeSet(random, &json, &plan);
    var text: Buf = .{};
    const framing = writeReply(random, &text, &plan, json.slice());
    const outcome = model(&plan);
    try checkLoad(state, &plan, &outcome, text.slice());
    countOutcome(&plan, &outcome, framing, counts);
    if (outcome.err == null and random.uintLessThan(u32, 8) == 0) try checkToken(state, &plan, &outcome, counts);
    if (fault == .none and random.uintLessThan(u32, 8) == 0) try checkMutated(random, &json, counts);
}

fn reachedAll(counts: *const Counts) bool {
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    for (counts.faults) |seen| if (seen == 0) return false;
    for (counts.skipped) |seen| if (seen == 0) return false;
    for (counts.loaded) |seen| if (seen == 0) return false;
    return counts.empty > 0 and counts.too_large > 0 and counts.repeated > 0 and counts.deepest > 0 and
        counts.fetch_failed > 0 and counts.token_taken > 0 and counts.token_signature > 0 and
        counts.token_unknown > 0 and counts.mutated_taken > 0 and counts.mutated_refused > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x5e75_0000_c0de_0019);
    const random = prng.random();
    var counts: Counts = .{};
    var state: State = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &state, &counts) catch |err| {
            std.debug.print("fuzz sso_keys: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz sso_keys: seed={d} loaded={d}/{d}/{d} empty={d} too large={d} repeated={d} deepest={d} fetch failed={d} token taken={d} signature={d} unknown={d} mutated taken={d} refused={d}\n", .{
        seed,                   counts.loaded[0],     counts.loaded[1],     counts.loaded[2],       counts.empty,
        counts.too_large,       counts.repeated,      counts.deepest,       counts.fetch_failed,    counts.token_taken,
        counts.token_signature, counts.token_unknown, counts.mutated_taken, counts.mutated_refused,
    });
    if (!reachedAll(&counts)) {
        for (counts.faults, 0..) |seen, index| {
            if (seen == 0) std.debug.print("fuzz sso_keys: fault {s} never came up\n", .{@tagName(@as(SetFault, @fromBackingInt(@intCast(index))))});
        }
        for (counts.skipped, 0..) |seen, index| {
            if (seen == 0) std.debug.print("fuzz sso_keys: key kind {s} never loaded\n", .{@tagName(@as(KeyKind, @fromBackingInt(@intCast(index))))});
        }
        return error.LimitMissed;
    }
}
