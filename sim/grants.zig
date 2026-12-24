//! Scope-grant workload for the simulation run: pilots choose features, grant them to
//! characters, remove access and lose tokens at EVE, while logins race each other.
//!
//! The real jobs run against the Postgres stand-in (src/pg/stand_in.zig), one stand-in
//! connection per job, all sharing one store: the login's link job (src/users/link.zig),
//! which stores a token only when its `scp` granted some known scope and every scope the
//! stored token held; the characters page's choice job (src/users/choose.zig), which sets a
//! person's features or removes a character's token; and the list job (src/users/list.zig),
//! which the page reads. EVE is the script: a grant asks for every scope the person's
//! features need, and EVE refuses it, grants it for another character the pilot picked on
//! its page, grants only some of it, or grants it whole. Two grants run at once, a
//! statement at a time in a random order; a removal runs while a grant is out, between its
//! statements; and a token is revoked at EVE, which deletes its row as a refused refresh
//! does (src/tokens/store.zig's `Forget`).
//!
//! Checked after every step:
//!   - each character's stored scopes are the model's: the scopes the last qualifying
//!     login of that very character was granted, so no token is kept that its pilot
//!     didn't grant, and a token never holds no scope;
//!   - a plain login, which asks for no scope, never changes a stored token;
//!   - the characters page's list reads each token's scopes and the person's features as
//!     the model holds them.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs must
//! match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const wire = cc.pg.wire;
const driver = cc.pg.driver;
const stand_in = cc.pg.stand_in;
const jwt = cc.sso.jwt;
const scopes = cc.sso.scopes;
const features = cc.users.features;
const seal = cc.tokens.seal;
const Link = cc.users.link.Link;
const Choose = cc.users.choose.Choose;
const List = cc.users.list.List;

pub const Error = error{InvariantBroken};

const ticks_total: u32 = 600;
/// Characters 0 and 1 are the first person's, 2 and 3 the second's.
const characters_max: u32 = 4;
const people_max: u32 = 2;
const first_character: i64 = 90_000_001;
/// Statements one job runs at most, with room: the link job's bound.
const statements_max: u32 = cc.users.link.statements_max + 1;
const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

pub const Counts = struct {
    plain: u64 = 0,
    grants: u64 = 0,
    refused: u64 = 0,
    other_character: u64 = 0,
    partial: u64 = 0,
    stored: u64 = 0,
    kept_fuller: u64 = 0,
    concurrent: u64 = 0,
    removed_during: u64 = 0,
    revoked: u64 = 0,
    choices: u64 = 0,
    lists: u64 = 0,
    trace: u64 = fnv_offset,
};

/// One job's stand-in connection: the bytes it wrote, run a statement at a time.
const Conn = struct {
    schema: u32 = 0,
    server: stand_in.StandIn = undefined,
    sent: [4096]u8 = undefined,
    writer: wire.Writer = undefined,
    exchange: driver.Exchange = undefined,
    statements: u32 = 0,
    done: bool = false,

    /// Starts `exchange` on a fresh connection to `store`. `conn` must stay put.
    fn start(conn: *Conn, store: *stand_in.Users, exchange: driver.Exchange) Error!void {
        conn.* = .{};
        conn.server = stand_in.StandIn.init(options, &conn.schema);
        conn.server.state = .ready;
        conn.server.users = store;
        conn.writer = .init(&conn.sent);
        conn.exchange = exchange;
        exchange.start(exchange.context, &conn.writer) catch return error.InvariantBroken;
        assert(conn.writer.written().len > 0);
        assert(!conn.done);
    }

    /// Runs the statement written last, and hands its answer to the job.
    fn step(conn: *Conn) Error!void {
        assert(!conn.done);
        if (conn.statements == statements_max) return error.InvariantBroken;
        conn.statements += 1;
        var answer: [4096]u8 = undefined;
        var output: stand_in.Output = .{ .buffer = &answer };
        const written = conn.writer.written();
        const taken = conn.server.feed(written, &output) catch return error.InvariantBroken;
        if (taken != written.len) return error.InvariantBroken;
        conn.writer = .init(&conn.sent);
        var position: u32 = 0;
        var frames: u32 = 0;
        while (position < output.length) : (frames += 1) {
            assert(frames < answer.len);
            const frame = wire.decodeFrame(answer[position..output.length]) catch return error.InvariantBroken;
            position += @intCast(frame.consumed);
            const outcome = conn.exchange.receive(conn.exchange.context, frame, &conn.writer) catch return error.InvariantBroken;
            if (outcome == .done) {
                conn.done = true;
                return if (position == output.length) {} else error.InvariantBroken;
            }
        }
        assert(conn.writer.written().len > 0);
    }

    fn finish(conn: *Conn) Error!void {
        assert(conn.statements <= statements_max);
        var count: u32 = 0;
        while (!conn.done) : (count += 1) {
            assert(count <= statements_max);
            try conn.step();
        }
        assert(conn.done);
    }
};

const options: stand_in.Options = .{ .user = "app", .database = "coalition", .password = "pencil" };

/// A sealed token as a login hands it over: the store only keeps its bytes.
const test_sealed: seal.Sealed = sealed: {
    var sealed: seal.Sealed = .{
        .version = seal.version,
        .key_id = 1,
        .nonce = @splat(0x4e),
        .tag = @splat(0x54),
        .ciphertext = @splat(0x63),
        .len = 8,
    };
    sealed.ciphertext[0] = 0x74;
    break :sealed sealed;
};

const Workload = struct {
    store: stand_in.Users = .{},
    prng: std.Random.DefaultPrng,
    counts: Counts = .{},
    /// The scopes each character's stored token holds, as the model has it; 0 with none.
    held: [characters_max]u64 = @splat(0),
    /// Each person's chosen features.
    chosen: [people_max]u64 = @splat(0),
    conns: [2]Conn = undefined,
    links: [2]Link = undefined,
    choose: Choose = undefined,
    list: List = undefined,

    fn random(self: *Workload) std.Random {
        return self.prng.random();
    }

    fn fold(self: *Workload, values: [3]u64) void {
        assert(self.counts.trace != 0);
        for (values) |value| self.counts.trace = (self.counts.trace ^ value) *% fnv_prime;
        assert(values[0] > 0);
    }
};

fn characterOf(index: u32) jwt.Character {
    assert(index < characters_max);
    const name = "Pilot A";
    var character: jwt.Character = .{
        .id = @intCast(first_character + index),
        .name = undefined,
        .name_len = name.len,
        .owner_hash = undefined,
        .owner_hash_len = 5,
    };
    @memcpy(character.name[0..name.len], name);
    character.name[name.len - 1] = 'A' + @as(u8, @intCast(index));
    @memcpy(character.owner_hash[0..5], "hash0");
    character.owner_hash[4] = '0' + @as(u8, @intCast(index));
    assert(character.id > 0);
    return character;
}

fn personOf(index: u32) u64 {
    assert(index < characters_max);
    const person: u64 = index / 2 + 1;
    assert(person <= people_max);
    return person;
}

/// Starts a login of character `index` that EVE granted `granted`, for its person.
fn startLink(w: *Workload, slot: u32, index: u32, granted: u64) Error!void {
    assert(slot < w.links.len);
    assert(granted & ~scopes.known == 0);
    var character = characterOf(index);
    character.scopes = granted;
    w.links[slot] = .init(&character, personOf(index), &test_sealed);
    try w.conns[slot].start(&w.store, w.links[slot].exchange());
    assert(w.links[slot].phase == .finding);
}

/// Applies an ended login to the model: a token is stored when it holds some scope and
/// every scope the stored one held. Checks the job agrees.
fn settleLink(w: *Workload, slot: u32, index: u32) Error!void {
    const job = &w.links[slot];
    assert(w.conns[slot].done);
    if (job.failure != null or job.result == null) return error.InvariantBroken;
    if (job.result.? != .linked) return error.InvariantBroken;
    const granted = job.character.scopes;
    const qualifies = granted != 0 and scopes.covers(granted, w.held[index]);
    if (qualifies != job.token_stored) return error.InvariantBroken;
    if (qualifies) {
        w.held[index] = granted;
        w.counts.stored += 1;
    } else if (granted != 0) w.counts.kept_fuller += 1;
    w.fold(.{ 1, index, @intFromBool(qualifies) });
}

fn runLink(w: *Workload, index: u32, granted: u64) Error!void {
    assert(index < characters_max);
    try startLink(w, 0, index, granted);
    try w.conns[0].finish();
    try settleLink(w, 0, index);
    assert(w.conns[0].done);
}

/// A plain login: no scope asked for, none granted, and the stored token untouched.
fn plainLogin(w: *Workload, index: u32) Error!void {
    const id = first_character + index;
    const stores_before: u32 = if (w.store.tokenRowConst(id)) |row| row.stores else 0;
    try runLink(w, index, 0);
    const stores_after: u32 = if (w.store.tokenRowConst(id)) |row| row.stores else 0;
    if (stores_after != stores_before) return error.InvariantBroken;
    w.counts.plain += 1;
    assert(w.counts.plain > 0);
}

/// A grant of the person's features: EVE refuses, grants another character the pilot
/// picked, grants some of the scopes, or grants them whole.
fn grant(w: *Workload, index: u32) Error!void {
    const person = personOf(index);
    // As the Grant button asks: the features' scopes and those the token holds already.
    const asked = features.scopesFor(w.chosen[person - 1]) | w.held[index];
    w.counts.grants += 1;
    const roll = w.random().uintLessThan(u32, 5);
    var target = index;
    var granted = asked;
    switch (roll) {
        0 => {
            w.counts.refused += 1;
            return w.fold(.{ 2, index, 0 });
        },
        1 => {
            target = index ^ 1; // The person's other character.
            w.counts.other_character += 1;
        },
        2 => {
            granted = asked & w.random().int(u64);
            w.counts.partial += 1;
        },
        else => {},
    }
    assert(personOf(target) == person);
    try runLink(w, target, granted);
}

/// Two grants at once, a statement at a time in a random order: the stores apply in the
/// order they ran.
fn twoGrants(w: *Workload) Error!void {
    const indexes = [2]u32{ w.random().uintLessThan(u32, characters_max), w.random().uintLessThan(u32, characters_max) };
    for (indexes, 0..) |index, slot| {
        const asked = features.scopesFor(features.known);
        try startLink(w, @intCast(slot), index, asked & w.random().int(u64));
    }
    // The order the two `Store` statements ran in; a login that stores nothing runs none.
    var order: [2]u32 = undefined;
    var stores: u32 = 0;
    var rounds: u32 = 0;
    while (!(w.conns[0].done and w.conns[1].done)) : (rounds += 1) {
        if (rounds > 2 * statements_max) return error.InvariantBroken;
        var slot: u32 = w.random().uintLessThan(u32, 2);
        if (w.conns[slot].done) slot ^= 1;
        const storing = w.links[slot].phase == .storing;
        try w.conns[slot].step();
        if (storing) {
            order[stores] = slot;
            stores += 1;
        }
    }
    // A login with no scope settles in any order: it changes nothing.
    for ([_]u32{ 0, 1 }) |slot| {
        if (w.links[slot].character.scopes == 0) try settleLink(w, slot, indexes[slot]);
    }
    for (order[0..stores]) |slot| try settleLink(w, slot, indexes[slot]);
    w.fold(.{ 4, stores, order[0] * @intFromBool(stores > 0) });
    w.counts.concurrent += 1;
}

/// A grant held between its statements while the person removes a character's access.
fn removeDuring(w: *Workload) Error!void {
    const index = w.random().uintLessThan(u32, characters_max);
    const removed = (index & ~@as(u32, 1)) + w.random().uintLessThan(u32, 2);
    try startLink(w, 0, index, features.scopesFor(features.known));
    const pause = w.random().uintLessThan(u32, 3);
    var steps: u32 = 0;
    while (steps < pause and !w.conns[0].done) : (steps += 1) try w.conns[0].step();
    w.choose = .init(.remove_access, personOf(removed), @intCast(first_character + removed));
    try w.conns[1].start(&w.store, w.choose.exchange());
    try w.conns[1].finish();
    if (w.choose.failure != null or !w.choose.chosen()) return error.InvariantBroken;
    w.held[removed] = 0;
    try w.conns[0].finish();
    try settleLink(w, 0, index);
    w.counts.removed_during += 1;
}

/// The person's features made a random set.
fn chooseFeatures(w: *Workload, person: u64) Error!void {
    assert(person >= 1 and person <= people_max);
    const set = features.known & w.random().int(u64);
    w.choose = .initFeatures(person, set);
    try w.conns[1].start(&w.store, w.choose.exchange());
    try w.conns[1].finish();
    if (w.choose.failure != null or !w.choose.chosen()) return error.InvariantBroken;
    w.chosen[person - 1] = set;
    w.counts.choices += 1;
    w.fold(.{ 3, person, set });
}

/// A token revoked at EVE: its refresh is refused, and the row goes.
fn revoke(w: *Workload, index: u32) void {
    assert(index < characters_max);
    const row = w.store.tokenRow(first_character + index) orelse return;
    assert(w.held[index] != 0);
    row.* = .{};
    w.held[index] = 0;
    w.counts.revoked += 1;
}

/// The characters page's list for `person` agrees with the model.
fn checkList(w: *Workload, person: u64) Error!void {
    w.list = .init(person);
    try w.conns[1].start(&w.store, w.list.exchange());
    try w.conns[1].finish();
    if (w.list.failure != null) return error.InvariantBroken;
    if (w.list.features != w.chosen[person - 1] and w.list.listed().len > 0) return error.InvariantBroken;
    for (w.list.listed()) |*row| {
        const index: u32 = @intCast(@as(i64, @intCast(row.id)) - first_character);
        if (index >= characters_max or personOf(index) != person) return error.InvariantBroken;
        if (row.scopes != w.held[index]) return error.InvariantBroken;
    }
    w.counts.lists += 1;
}

/// Every stored token is the model's, and holds some known scope.
fn checkTokens(w: *const Workload) Error!void {
    var count: u32 = 0;
    for (0..characters_max) |index| {
        const row = w.store.tokenRowConst(first_character + @as(i64, @intCast(index)));
        const held: u64 = if (row) |token| @intCast(token.scopes) else 0;
        if (held != w.held[index]) return error.InvariantBroken;
        if (row != null and (held == 0 or held & ~scopes.known != 0)) return error.InvariantBroken;
        count += @intFromBool(row != null);
    }
    if (count != w.store.tokenCount()) return error.InvariantBroken;
}

fn tick(w: *Workload) Error!void {
    const index = w.random().uintLessThan(u32, characters_max);
    switch (w.random().uintLessThan(u32, 8)) {
        0 => try plainLogin(w, index),
        1 => try chooseFeatures(w, personOf(index)),
        2, 3 => try grant(w, index),
        4 => try twoGrants(w),
        5 => try removeDuring(w),
        6 => revoke(w, index),
        else => try checkList(w, personOf(index)),
    }
    try checkTokens(w);
    assert(w.counts.trace != 0);
}

var workloads: [2]Workload = undefined;

/// Runs the workload once for `seed`, into `w`.
fn runOnce(w: *Workload, seed: u64) Error!Counts {
    w.* = .{ .prng = .init(seed) };
    // The people and their characters, from plain logins: the first of each makes them.
    for (0..characters_max) |index| {
        var character = characterOf(@intCast(index));
        character.scopes = 0;
        const session: ?u64 = if (index % 2 == 0) null else personOf(@intCast(index));
        w.links[0] = .init(&character, session, &test_sealed);
        try w.conns[0].start(&w.store, w.links[0].exchange());
        try w.conns[0].finish();
        if (w.links[0].failure != null or w.store.characterRow(@intCast(character.id)) == null) return error.InvariantBroken;
    }
    var at: u32 = 0;
    while (at < ticks_total) : (at += 1) try tick(w);
    assert(w.counts.trace != fnv_offset);
    return w.counts;
}

/// Runs the workload twice for `seed`: both runs must match, count for count.
pub fn run(seed: u64) Error!Counts {
    const first = try runOnce(&workloads[0], seed);
    const second = try runOnce(&workloads[1], seed);
    if (!std.meta.eql(first, second)) return error.InvariantBroken;
    assert(first.trace == second.trace);
    return first;
}
