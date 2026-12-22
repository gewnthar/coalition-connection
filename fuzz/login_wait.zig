//! Fuzz target for the login callback's state and cookie check
//! (`cc.sessions.login_wait.callbackKey`).
//!
//! Each iteration draws the `state` query parameter and a Cookie header the way a browser,
//! or someone forging a callback, could send them, and checks the answer against a model
//! that knows the rules from the doc comments: the state is exactly `token_len` unpadded
//! base64url characters, checked before the cookies are looked at; the header is split at
//! every `;`, each pair trimmed of spaces and tabs, its name everything before the first
//! `=`; a second `__Host-login` pair is a duplicate whatever it holds; and the login goes
//! on only when the one `__Host-login` value equals the state byte for byte. The model
//! splits, trims and compares with its own loops, never with the parser's calls.
//!
//! States come valid, at every length from three under to three past the token, with one
//! byte swapped for any byte value, or as random bytes up to about twice the token. Headers
//! hold up to `pairs_max` pairs: the login cookie holding the state, a near miss with one
//! character changed (often the first or last), the state cut or grown by one, another
//! token, an empty value, or an oversized value; look-alike names (another case, a suffix,
//! a space before `=`, no `=` at all) sometimes holding the state; padding of spaces and
//! tabs, empty pairs, a byte swapped anywhere, or a header of random bytes.
//!
//! The run fails with `error.LimitMissed` unless it reached: a login accepted, accepted
//! with a tab beside its cookie, and accepted beside an oversized cookie; each kind of bad
//! state (empty, short, long, a bad byte at the right length); a duplicate, and one whose
//! two values both equal the state; no cookie, a cookie of the wrong length, one with
//! another value, and near misses at the first and the last character; a look-alike name
//! holding the state that is not taken for the cookie; a bad state refused as such while the
//! cookie was repeated too; and a duplicate refused as such while its first value was wrong.
//! Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const login_wait = cc.sessions.login_wait;

pub const Error = error{ Mismatch, LimitMissed };

const token_len: u32 = login_wait.token_len;
/// States run well past the token, so every length near it and a long one come up.
const state_max: u32 = 2 * token_len + 8;
/// Room for several pairs plus one oversized cookie.
const header_max: u32 = 4096;
/// The longest value an oversized cookie draws.
const oversized_max: u32 = 2048;
const pairs_max: u32 = 6;
const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
const login_name = "__Host-login";
/// Names a careless parser might take for the login cookie.
const lookalikes = [_][]const u8{ "__host-login", "__Host-login2", "__Host-login ", "_Host-login", "Host-login" };
const others = [_][]const u8{ "a", "theme", "__Host-session", "login" };

comptime {
    assert(alphabet.len == 64);
    assert(header_max <= cc.constants.http_request_size_max);
    assert(state_max <= cc.constants.http_request_size_max);
    // Every pair but one stays small, so an oversized one still fits.
    assert(oversized_max + pairs_max * (state_max + 32) < header_max);
    assert(std.mem.eql(u8, login_name, login_wait.cookie_name));
}

const Counts = struct {
    iterations: u32 = 0,
    ok: u32 = 0,
    ok_tab: u32 = 0,
    ok_oversized: u32 = 0,
    state_empty: u32 = 0,
    state_short: u32 = 0,
    state_long: u32 = 0,
    state_byte: u32 = 0,
    duplicate: u32 = 0,
    duplicate_same: u32 = 0,
    unbound_none: u32 = 0,
    unbound_length: u32 = 0,
    unbound_value: u32 = 0,
    near_first: u32 = 0,
    near_last: u32 = 0,
    lookalike: u32 = 0,
    state_over_duplicate: u32 = 0,
    duplicate_over_value: u32 = 0,
};

/// What the generator put in a header, for counting; the model never reads it.
const Drawn = struct {
    tab_by_login: bool = false,
    oversized: bool = false,
    lookalike_state: bool = false,
    /// Where the last near-miss login value differs from the state.
    near_index: ?u32 = null,
};

fn Text(comptime capacity: u32) type {
    return struct {
        const Self = @This();
        bytes: [capacity]u8 = undefined,
        len: u32 = 0,

        fn slice(text: *const Self) []const u8 {
            assert(text.len <= capacity);
            return text.bytes[0..text.len];
        }

        /// Appends `part` whole, or nothing when it doesn't fit.
        fn append(text: *Self, part: []const u8) void {
            assert(text.len <= capacity);
            if (part.len > capacity - text.len) return;
            @memcpy(text.bytes[text.len..][0..part.len], part);
            text.len += @intCast(part.len);
            assert(text.len <= capacity);
        }

        fn appendAlphabet(text: *Self, random: std.Random, count: u32) void {
            assert(text.len <= capacity);
            const end = @min(capacity, text.len + count);
            while (text.len < end) : (text.len += 1) {
                text.bytes[text.len] = alphabet[random.uintLessThan(u32, alphabet.len)];
            }
            assert(text.len <= capacity);
        }
    };
}

const State = Text(state_max);
const Header = Text(header_max);

fn isAlphabet(byte: u8) bool {
    return (byte >= 'A' and byte <= 'Z') or (byte >= 'a' and byte <= 'z') or
        (byte >= '0' and byte <= '9') or byte == '-' or byte == '_';
}

fn modelStateValid(state: []const u8) bool {
    if (state.len != token_len) return false;
    for (state) |byte| {
        if (!isAlphabet(byte)) return false;
    }
    return true;
}

fn isPadding(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

/// The login cookies the model finds in `header`: how many, and the first two values.
const Found = struct { count: u32 = 0, value: []const u8 = "", second: []const u8 = "" };

fn modelCookies(header: []const u8) Found {
    var found: Found = .{};
    var start: usize = 0;
    var index: usize = 0;
    while (index <= header.len) : (index += 1) {
        if (index < header.len and header[index] != ';') continue;
        var first = start;
        var last = index;
        while (first < last and isPadding(header[first])) first += 1;
        while (last > first and isPadding(header[last - 1])) last -= 1;
        start = index + 1;
        var equals = first;
        while (equals < last and header[equals] != '=') equals += 1;
        if (equals == last) continue;
        if (!std.mem.eql(u8, header[first..equals], login_name)) continue;
        found.count += 1;
        if (found.count == 1) found.value = header[equals + 1 .. last];
        if (found.count == 2) found.second = header[equals + 1 .. last];
    }
    assert(start == header.len + 1);
    return found;
}

fn drawState(random: std.Random, state: *State) void {
    assert(state.len == 0);
    switch (random.uintLessThan(u8, 10)) {
        0...4 => state.appendAlphabet(random, token_len),
        5 => state.appendAlphabet(random, token_len - 3 + random.uintAtMost(u32, 6)),
        6 => {
            state.appendAlphabet(random, token_len);
            state.bytes[random.uintLessThan(u32, token_len)] = random.int(u8);
        },
        7 => state.appendAlphabet(random, random.uintAtMost(u32, state_max)),
        else => {
            state.len = random.uintAtMost(u32, state_max);
            random.bytes(state.bytes[0..state.len]);
        },
    }
    assert(state.len <= state_max);
}

/// A position for a near miss: the first, the last, or any character.
fn nearIndex(random: std.Random, len: u32) u32 {
    assert(len > 0);
    return switch (random.uintLessThan(u8, 3)) {
        0 => 0,
        1 => len - 1,
        else => random.uintLessThan(u32, len),
    };
}

fn appendLoginValue(random: std.Random, header: *Header, state: []const u8, drawn: *Drawn) void {
    switch (random.uintLessThan(u8, 9)) {
        0...3 => header.append(state),
        4 => if (state.len > 0) {
            const at = header.len;
            header.append(state);
            if (header.len != at + state.len) return;
            const index = nearIndex(random, @intCast(state.len));
            const old = header.bytes[at + index];
            const shift = 1 + random.uintLessThan(u32, alphabet.len - 1);
            const old_index: u32 = @intCast(std.mem.findScalar(u8, alphabet, old) orelse 0);
            header.bytes[at + index] = alphabet[(old_index + shift) % alphabet.len];
            assert(header.bytes[at + index] != old or !isAlphabet(old));
            drawn.near_index = index;
        },
        5 => if (random.boolean() and state.len > 0) header.append(state[0 .. state.len - 1]) else {
            header.append(state);
            header.appendAlphabet(random, 1);
        },
        6 => header.appendAlphabet(random, token_len),
        7 => {},
        else => {
            drawn.oversized = true;
            if (random.boolean()) header.append(state);
            header.appendAlphabet(random, token_len + 1 + random.uintLessThan(u32, oversized_max - token_len));
        },
    }
}

fn appendPadding(random: std.Random, header: *Header) bool {
    var tab = false;
    const count = random.uintAtMost(u32, 2);
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const pad: []const u8 = if (random.uintLessThan(u8, 3) == 0) "\t" else " ";
        tab = tab or pad[0] == '\t';
        header.append(pad);
    }
    assert(index == count);
    return tab;
}

fn appendPair(random: std.Random, header: *Header, state: []const u8, drawn: *Drawn) void {
    const tab_before = appendPadding(random, header);
    switch (random.uintLessThan(u8, 10)) {
        0...3 => {
            header.append(login_name ++ "=");
            appendLoginValue(random, header, state, drawn);
            const tab_after = appendPadding(random, header);
            drawn.tab_by_login = drawn.tab_by_login or tab_before or tab_after;
            return;
        },
        4, 5 => {
            header.append(lookalikes[random.uintLessThan(u32, lookalikes.len)]);
            header.append("=");
            if (random.boolean()) {
                header.append(state);
                drawn.lookalike_state = true;
            } else header.appendAlphabet(random, random.uintAtMost(u32, token_len));
        },
        6 => {
            header.append(login_name);
            if (random.boolean()) header.append(state);
        },
        7 => {},
        else => {
            header.append(others[random.uintLessThan(u32, others.len)]);
            header.append("=");
            if (random.uintLessThan(u8, 8) == 0) {
                drawn.oversized = true;
                header.appendAlphabet(random, token_len + 1 + random.uintLessThan(u32, oversized_max - token_len));
            } else header.appendAlphabet(random, random.uintAtMost(u32, 12));
        },
    }
    _ = appendPadding(random, header);
}

fn drawHeader(random: std.Random, header: *Header, state: []const u8, drawn: *Drawn) void {
    assert(header.len == 0);
    if (random.uintLessThan(u8, 32) == 0) {
        header.len = random.uintAtMost(u32, 256);
        random.bytes(header.bytes[0..header.len]);
        return;
    }
    const pairs = random.uintAtMost(u32, pairs_max);
    var index: u32 = 0;
    while (index < pairs) : (index += 1) {
        if (index > 0) header.append(if (random.uintLessThan(u8, 4) == 0) ";" else "; ");
        appendPair(random, header, state, drawn);
    }
    assert(index == pairs);
    if (header.len > 0 and random.uintLessThan(u8, 16) == 0) {
        header.bytes[random.uintLessThan(u32, header.len)] = random.int(u8);
    }
    assert(header.len <= header_max);
}

fn countStateInvalid(counts: *Counts, state: []const u8, found: Found) void {
    assert(!modelStateValid(state));
    if (state.len == 0) {
        counts.state_empty += 1;
    } else if (state.len < token_len) {
        counts.state_short += 1;
    } else if (state.len > token_len) {
        counts.state_long += 1;
    } else counts.state_byte += 1;
    if (found.count >= 2) counts.state_over_duplicate += 1;
}

fn countUnbound(counts: *Counts, state: []const u8, found: Found, drawn: *const Drawn) void {
    assert(modelStateValid(state));
    assert(found.count <= 1);
    if (found.count == 0) {
        counts.unbound_none += 1;
        if (drawn.lookalike_state) counts.lookalike += 1;
    } else if (found.value.len != token_len) {
        counts.unbound_length += 1;
    } else {
        counts.unbound_value += 1;
        // The near miss is the only login value, and it differs at exactly one place.
        if (drawn.near_index) |index| {
            if (std.mem.eql(u8, found.value[0..index], state[0..index]) and
                std.mem.eql(u8, found.value[index + 1 ..], state[index + 1 ..]))
            {
                if (index == 0) counts.near_first += 1;
                if (index == token_len - 1) counts.near_last += 1;
            }
        }
    }
}

/// The error the model expects, or null when the login goes on.
fn wantError(state: []const u8, found: Found) ?login_wait.StateError {
    if (!modelStateValid(state)) return error.StateInvalid;
    if (found.count >= 2) return error.CookieDuplicate;
    if (found.count == 0) return error.StateNotBound;
    if (!std.mem.eql(u8, found.value, state)) return error.StateNotBound;
    return null;
}

fn countRefusal(counts: *Counts, state: []const u8, found: Found, drawn: *const Drawn) void {
    const want = wantError(state, found).?;
    switch (want) {
        error.StateInvalid => countStateInvalid(counts, state, found),
        error.CookieDuplicate => {
            counts.duplicate += 1;
            if (!std.mem.eql(u8, found.value, state)) counts.duplicate_over_value += 1;
            if (std.mem.eql(u8, found.value, state) and std.mem.eql(u8, found.second, state)) {
                counts.duplicate_same += 1;
            }
        },
        error.StateNotBound => countUnbound(counts, state, found, drawn),
    }
}

fn step(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    var state: State = .{};
    var header: Header = .{};
    var drawn: Drawn = .{};
    drawState(random, &state);
    drawHeader(random, &header, state.slice(), &drawn);
    const found = modelCookies(header.slice());
    const want = wantError(state.slice(), found);
    const got = login_wait.callbackKey(state.slice(), header.slice()) catch |err| {
        if (want == null or err != want.?) return error.Mismatch;
        countRefusal(counts, state.slice(), found, &drawn);
        return;
    };
    if (want != null) return error.Mismatch;
    if (!std.mem.eql(u8, got[0..login_wait.key_prefix.len], "login:")) return error.Mismatch;
    if (!std.mem.eql(u8, got[login_wait.key_prefix.len..], state.slice())) return error.Mismatch;
    counts.ok += 1;
    if (drawn.tab_by_login) counts.ok_tab += 1;
    if (drawn.oversized) counts.ok_oversized += 1;
}

fn reachedAll(counts: *const Counts) bool {
    return counts.ok > 0 and counts.ok_tab > 0 and counts.ok_oversized > 0 and
        counts.state_empty > 0 and counts.state_short > 0 and counts.state_long > 0 and
        counts.state_byte > 0 and counts.duplicate > 0 and counts.duplicate_same > 0 and
        counts.unbound_none > 0 and counts.unbound_length > 0 and counts.unbound_value > 0 and
        counts.near_first > 0 and counts.near_last > 0 and counts.lookalike > 0 and
        counts.state_over_duplicate > 0 and counts.duplicate_over_value > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x10a1_7000_c00c_1e00);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz login_wait: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz login_wait: seed={d} ok={d} tab={d} oversized={d} state empty={d} short={d} " ++
        "long={d} byte={d} duplicate={d} same={d} unbound none={d} length={d} value={d} near first={d} " ++
        "last={d} lookalike={d} state over duplicate={d} duplicate over value={d}\n", .{
        seed,                        counts.ok,                   counts.ok_tab,       counts.ok_oversized,
        counts.state_empty,          counts.state_short,          counts.state_long,   counts.state_byte,
        counts.duplicate,            counts.duplicate_same,       counts.unbound_none, counts.unbound_length,
        counts.unbound_value,        counts.near_first,           counts.near_last,    counts.lookalike,
        counts.state_over_duplicate, counts.duplicate_over_value,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
