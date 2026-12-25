//! Key-rotation workload for the simulation run: the re-encrypt sweep moving tokens,
//! contact addresses and Discord webhooks to the current key while the app keeps changing
//! addresses and webhooks.
//!
//! The real sweep (src/tokens/sweep.zig) runs its real jobs against a scripted Postgres
//! that holds `esi_tokens` and `contact_addresses` in memory. The scripted server reads the
//! bytes the job wrote: the Parse names the statement, the Bind its values. A batch read
//! answers the rows sealed under the bound key after the bound cursor, in order, up to the
//! batch size; a write moves its row only while the row holds the nonce bound with it, as
//! the UPDATE's WHERE does. Between any two statements of a job, pilots set a new pending
//! address, or remove both, each sealed under the current key as the app seals; or confirm
//! as the app does, in two steps: a read of the pending token, then a confirmation that
//! moves the address only while the row still holds that token, as `Confirm` does.
//! Jobs fail now and then partway through, and the process restarts now and then, so the
//! sweep starts over from its first pass.
//!
//! Checked as the run goes:
//!   - every address and token held opens under the current key file, bound to its user or
//!     character, as the text it was last given: none is lost, and none goes back to an
//!     older one;
//!   - a write never moves a row the app changed since the read.
//! Each time the sweep finishes, no token and no address is left under the previous key; at
//! the end, once faults stop, a sweep started afresh finishes within a bound.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs must
//! match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const wire = cc.pg.wire;
const driver = cc.pg.driver;
const keys_file = cc.tokens.keys;
const seal = cc.tokens.seal;
const sweep_type = cc.tokens.sweep;
const bindValues = cc.pg.stand_in.bindValues;
const Keys = keys_file.Keys;

pub const Error = error{InvariantBroken};

const users_max: u32 = 40;
const characters_max: u32 = 6;
const first_character: u64 = 90_000_001;
const ticks_total: u64 = 900;
/// From this tick on, no job fails and the process doesn't restart.
const calm_from: u64 = 600;
const interval_ns = cc.constants.token_sweep_interval_ns;
const rows_max = cc.tokens.store.sweep_rows_max;
/// Batches a calm sweep needs at most: each pass reads every row once, a batch at a time,
/// and ends with one batch that finds none; one tick a batch.
const calm_ticks_max: u64 = 3 * (users_max / rows_max + 2);

comptime {
    assert(calm_from + calm_ticks_max < ticks_total);
    assert(users_max > rows_max);
}

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

pub const Counts = struct {
    batches: u64 = 0,
    moved: u64 = 0,
    writes_missed: u64 = 0,
    sets: u64 = 0,
    confirms: u64 = 0,
    removes: u64 = 0,
    failures: u64 = 0,
    restarts: u64 = 0,
    checks: u64 = 0,
    finished_at: u64 = 0,
    finishes: u64 = 0,
    trace: u64 = fnv_offset,
};

/// One sealed value the model holds, and the version of the text it was last given. A
/// pending address's version stands for its one-time token: a new request draws a new one,
/// and the sweep never changes it.
const Slot = struct {
    present: bool = false,
    version: u32 = 0,
    sealed: seal.Sealed = undefined,
};

/// Moves `from` into `to`, copying only the ciphertext's bytes, and empties `from`.
fn move(to: *Slot, from: *Slot) void {
    assert(from.present);
    assert(from.sealed.len > 0 and from.sealed.len <= seal.token_size_max);
    to.present = true;
    to.version = from.version;
    to.sealed.version = from.sealed.version;
    to.sealed.key_id = from.sealed.key_id;
    to.sealed.nonce = from.sealed.nonce;
    to.sealed.tag = from.sealed.tag;
    to.sealed.len = from.sealed.len;
    @memcpy(to.sealed.ciphertext[0..from.sealed.len], from.sealed.ciphertextSlice());
    from.present = false;
}

const Random = struct {
    prng: std.Random.DefaultPrng,

    pub fn randomBytes(self: *Random, buffer: []u8) cc.io.RandomError!void {
        assert(buffer.len > 0);
        self.prng.random().bytes(buffer);
    }
};

/// Takes the one job the sweep submits.
const Storage = struct {
    stopping: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(self: *Storage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == sweep_type.job_tag and now > 0);
        assert(self.exchange == null);
        self.exchange = exchange;
    }
};

const Sweep = sweep_type.Sweep(Random);
const Table = enum { tokens, confirmed, pending, hooks };

const Workload = struct {
    prng: std.Random.DefaultPrng,
    random: Random,
    previous: Keys,
    rotated: Keys,
    sweep: Sweep,
    storage: Storage,
    tokens: [characters_max]Slot,
    confirmed: [users_max]Slot,
    pending: [users_max]Slot,
    /// Discord webhooks (src/alerts/hook.zig), one a user, sealed to the user.
    hooks: [users_max]Slot,
    /// The pending token each user's confirmation read, by user: 0 for none.
    read_token: [users_max]u32,
    versions: u32,
    tick: u64,
    counts: Counts,
    wire_buffer: [16 * 1024]u8,
    answer: Answer,

    fn fold(w: *Workload, value: u64) void {
        w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
    }

    fn percent(w: *Workload, chance: u32) bool {
        assert(chance <= 100);
        return w.prng.random().uintLessThan(u32, 100) < chance;
    }
};

/// The text the model gave a value: unique per version, so an older one is told apart.
fn textOf(buffer: *[64]u8, id: u64, version: u32) []const u8 {
    assert(id > 0 and version > 0);
    const text = std.fmt.bufPrint(buffer, "pilot{d}-v{d}@example.org", .{ id, version }) catch unreachable;
    assert(text.len >= "pilot1-v1@example.org".len);
    return text;
}

fn kindOf(table: Table) seal.Kind {
    return switch (table) {
        .tokens => .esi_refresh,
        .confirmed, .pending => .contact_address,
        .hooks => .alert_hook,
    };
}

fn idOf(table: Table, index: u32) u64 {
    assert(index < (if (table == .tokens) characters_max else users_max));
    const id = if (table == .tokens) first_character + index else index + 1;
    assert(id > 0);
    return id;
}

fn slots(w: *Workload, table: Table) []Slot {
    return switch (table) {
        .tokens => &w.tokens,
        .confirmed => &w.confirmed,
        .pending => &w.pending,
        .hooks => &w.hooks,
    };
}

/// Gives the slot a new text, sealed under `keys`' current key.
fn give(w: *Workload, keys: *const Keys, table: Table, index: u32) void {
    const slot = &slots(w, table)[index];
    w.versions += 1;
    var buffer: [64]u8 = undefined;
    const text = textOf(&buffer, idOf(table, index), w.versions);
    seal.seal(Random, &w.random, keys, kindOf(table), idOf(table, index), text, &slot.sealed) catch unreachable;
    assert(slot.sealed.key_id == keys.current());
    slot.present = true;
    slot.version = w.versions;
}

/// A pilot's change, as the app makes it: a new pending address; a confirmation's read of
/// the pending token, or its confirmation, which moves the address only while the row
/// holds the token read; or both removed.
fn act(w: *Workload) void {
    const choice = w.prng.random().uintLessThan(u32, 6);
    var index = w.prng.random().uintLessThan(u32, users_max);
    if (choice == 2) {
        // A confirmation follows a read: the first user from here whose read is out.
        var tried: u32 = 0;
        while (tried < users_max and w.read_token[index] == 0) : (tried += 1) index = (index + 1) % users_max;
    }
    const pending = &w.pending[index];
    switch (choice) {
        0 => {
            give(w, &w.rotated, .pending, index);
            w.counts.sets += 1;
        },
        1 => w.read_token[index] = if (pending.present) pending.version else 0,
        2 => {
            const read = w.read_token[index];
            w.read_token[index] = 0;
            if (read != 0 and pending.present and pending.version == read) {
                move(&w.confirmed[index], pending);
                w.counts.confirms += 1;
            }
        },
        3 => {
            w.confirmed[index].present = false;
            pending.present = false;
            w.counts.removes += 1;
        },
        // A webhook set or replaced, or removed.
        4 => give(w, &w.rotated, .hooks, index),
        else => w.hooks[index].present = false,
    }
    assert(!pending.present or pending.version > 0);
    w.fold(index);
}

/// Nothing is left under the previous key: what a finished sweep promises.
fn checkFinished(w: *Workload) Error!void {
    assert(w.sweep.state == .finished);
    inline for (.{ Table.tokens, Table.confirmed, Table.pending, Table.hooks }) |table| {
        for (slots(w, table)) |*slot| {
            if (slot.present and slot.sealed.key_id != w.rotated.current()) return error.InvariantBroken;
        }
    }
    w.counts.finishes += 1;
}

/// Every value held opens under the current key file as its last text.
fn check(w: *Workload) Error!void {
    inline for (.{ Table.tokens, Table.confirmed, Table.pending, Table.hooks }) |table| {
        for (slots(w, table), 0..) |*slot, at| {
            if (!slot.present) continue;
            const index: u32 = @intCast(at);
            var plain: seal.Plain = .{};
            defer plain.wipe();
            seal.open(&w.rotated, slot.sealed.stored(), kindOf(table), idOf(table, index), &plain) catch return error.InvariantBroken;
            var buffer: [64]u8 = undefined;
            if (!std.mem.eql(u8, plain.slice(), textOf(&buffer, idOf(table, index), slot.version))) return error.InvariantBroken;
        }
    }
    w.counts.checks += 1;
}

/// Backend messages for one statement's answer.
const Answer = struct {
    buffer: [8192]u8 = undefined,
    length: u32 = 0,

    fn message(self: *Answer, kind: u8, body: []const u8) void {
        assert(self.length + 5 + body.len <= self.buffer.len);
        self.buffer[self.length] = kind;
        std.mem.writeInt(i32, self.buffer[self.length + 1 ..][0..4], @intCast(body.len + 4), .big);
        @memcpy(self.buffer[self.length + 5 ..][0..body.len], body);
        self.length += @intCast(5 + body.len);
    }

    /// ParseComplete, BindComplete and a binary RowDescription of `oids`.
    fn head(self: *Answer, oids: []const i32) void {
        assert(oids.len > 0 and oids.len <= 6);
        var body: [2 + 6 * 20]u8 = undefined;
        std.mem.writeInt(i16, body[0..2], @intCast(oids.len), .big);
        var at: u32 = 2;
        for (oids) |oid| {
            // Name "c", no table or column, the type, any size and modifier, binary.
            @memcpy(body[at..][0..8], "c\x00\x00\x00\x00\x00\x00\x00");
            std.mem.writeInt(i32, body[at + 8 ..][0..4], oid, .big);
            @memcpy(body[at + 12 ..][0..8], "\xff\xff\xff\xff\xff\xff\x00\x01");
            at += 20;
        }
        self.message('1', "");
        self.message('2', "");
        self.message('T', body[0..at]);
    }

    fn row(self: *Answer, values: []const []const u8) void {
        var body: [2 + 6 * 4 + 8 + 2 + 2 + 24 + 16 + seal.token_size_max]u8 = undefined;
        std.mem.writeInt(i16, body[0..2], @intCast(values.len), .big);
        var at: u32 = 2;
        for (values) |value| {
            std.mem.writeInt(i32, body[at..][0..4], @intCast(value.len), .big);
            @memcpy(body[at + 4 ..][0..value.len], value);
            at += @intCast(4 + value.len);
        }
        self.message('D', body[0..at]);
    }

    fn end(self: *Answer) void {
        self.message('C', "SELECT 1\x00");
        self.message('Z', "I");
    }
};

/// The statement the job wrote, and its Bind's values.
const Written = struct {
    table: Table,
    write: bool,
    values: [8]?[]const u8,
    count: u32,
};

/// Reads the Parse and the Bind out of the bytes the job wrote.
fn readWritten(bytes: []const u8) Error!Written {
    var written: Written = .{ .table = .tokens, .write = false, .values = @splat(null), .count = 0 };
    var parsed = false;
    var bound = false;
    var at: usize = 0;
    var messages: u32 = 0;
    while (at < bytes.len and messages < 8) : (messages += 1) {
        if (bytes.len - at < 5) return error.InvariantBroken;
        const length: usize = @intCast(std.mem.readInt(i32, bytes[at + 1 ..][0..4], .big));
        if (length < 4 or at + 1 + length > bytes.len) return error.InvariantBroken;
        const body = bytes[at + 5 .. at + 1 + length];
        switch (bytes[at]) {
            'P' => {
                const sql = body[std.mem.findScalar(u8, body, 0).? + 1 ..];
                written.write = std.mem.startsWith(u8, sql, "UPDATE");
                written.table = if (std.mem.find(u8, sql, "esi_tokens") != null) .tokens else if (std.mem.find(u8, sql, "alert_hooks") != null)
                    .hooks
                else if (std.mem.find(u8, sql, "confirmed_") != null) .confirmed else .pending;
                parsed = true;
            },
            'B' => {
                written.count = bindValues(body, &written.values) catch return error.InvariantBroken;
                bound = true;
            },
            else => {},
        }
        at += 1 + length;
    }
    if (!parsed or !bound) return error.InvariantBroken;
    return written;
}

fn int(comptime T: type, bytes: ?[]const u8) Error!T {
    const value = bytes orelse return error.InvariantBroken;
    if (value.len != @sizeOf(T)) return error.InvariantBroken;
    return std.mem.readInt(T, value[0..@sizeOf(T)], .big);
}

/// A batch read: the rows under the bound key after the bound cursor, in order.
fn answerRead(w: *Workload, written: *const Written) Error!void {
    if (written.count != 2) return error.InvariantBroken;
    const key = try int(i16, written.values[0]);
    const after = try int(i64, written.values[1]);
    if (key != 1 or after < 0) return error.InvariantBroken;
    const answer = &w.answer;
    answer.head(&.{ 20, 21, 21, 17, 17, 17 });
    var rows: u32 = 0;
    for (slots(w, written.table), 0..) |*slot, at| {
        const id = idOf(written.table, @intCast(at));
        if (!slot.present or slot.sealed.key_id != key or id <= after) continue;
        if (rows == rows_max) break;
        rows += 1;
        var id_bytes: [8]u8 = undefined;
        std.mem.writeInt(i64, &id_bytes, @intCast(id), .big);
        const version: [2]u8 = .{ 0, slot.sealed.version };
        const key_bytes: [2]u8 = .{ 0, slot.sealed.key_id };
        answer.row(&.{ &id_bytes, &version, &key_bytes, &slot.sealed.nonce, &slot.sealed.tag, slot.sealed.ciphertextSlice() });
    }
    answer.end();
    w.counts.batches += 1;
    w.fold(rows);
}

/// A reseal: moves its row only while it holds the bound nonce.
fn answerWrite(w: *Workload, written: *const Written) Error!void {
    if (written.count != 7) return error.InvariantBroken;
    const id: u64 = @intCast(try int(i64, written.values[0]));
    const all = slots(w, written.table);
    const first = idOf(written.table, 0);
    if (id < first or id - first >= all.len) return error.InvariantBroken;
    const slot = &all[id - first];
    const nonce = written.values[3] orelse return error.InvariantBroken;
    const tag = written.values[4] orelse return error.InvariantBroken;
    const ciphertext = written.values[5] orelse return error.InvariantBroken;
    const old = written.values[6] orelse return error.InvariantBroken;
    if (nonce.len != seal.nonce_length or tag.len != seal.tag_length or old.len != seal.nonce_length) return error.InvariantBroken;
    if (ciphertext.len == 0 or ciphertext.len > seal.token_size_max) return error.InvariantBroken;
    const answer = &w.answer;
    answer.head(&.{20});
    if (slot.present and std.mem.eql(u8, &slot.sealed.nonce, old)) {
        slot.sealed.version = @intCast(try int(i16, written.values[1]));
        slot.sealed.key_id = @intCast(try int(i16, written.values[2]));
        @memcpy(&slot.sealed.nonce, nonce);
        @memcpy(&slot.sealed.tag, tag);
        @memcpy(slot.sealed.ciphertext[0..ciphertext.len], ciphertext);
        slot.sealed.len = @intCast(ciphertext.len);
        w.counts.moved += 1;
        answer.row(&.{written.values[0].?});
    } else {
        w.counts.writes_missed += 1;
    }
    answer.end();
    w.fold(id);
}

/// Runs the job the sweep submitted, statement by statement, with pilots' changes and,
/// before the calm, a failure now and then between them.
fn runJob(w: *Workload, now: u64) Error!void {
    const exchange = w.storage.exchange.?;
    w.storage.exchange = null;
    var writer: wire.Writer = .init(&w.wire_buffer);
    exchange.start(exchange.context, &writer) catch return error.InvariantBroken;
    var statements: u32 = 0;
    while (statements < rows_max + 2) : (statements += 1) {
        if (w.tick < calm_from and w.percent(8)) {
            w.counts.failures += 1;
            w.sweep.onDone(.{ .tag = sweep_type.job_tag, .result = error.ConnectionUnavailable }, now);
            return;
        }
        const written = try readWritten(writer.written());
        w.answer.length = 0;
        if (written.write) try answerWrite(w, &written) else try answerRead(w, &written);
        if (w.percent(30)) act(w);
        try check(w);
        writer = .init(&w.wire_buffer);
        var position: u32 = 0;
        var last: driver.Exchange.Step = .pending;
        while (position < w.answer.length) {
            const frame = wire.decodeFrame(w.answer.buffer[position..w.answer.length]) catch return error.InvariantBroken;
            position += frame.consumed;
            last = exchange.receive(exchange.context, frame, &writer) catch return error.InvariantBroken;
        }
        if (last == .done) {
            w.sweep.onDone(.{ .tag = sweep_type.job_tag, .result = {} }, now);
            return;
        }
    }
    return error.InvariantBroken;
}

fn step(w: *Workload) Error!void {
    w.tick += 1;
    const now = w.tick * interval_ns;
    // The calm starts with a restart, so the bound covers a whole sweep from its start.
    if (w.tick == calm_from or (w.tick < calm_from and w.percent(2))) {
        // A restart: the new process's sweep starts over from the tokens.
        w.sweep = Sweep.init(&w.random, &w.rotated, now);
        w.storage = .{};
        w.counts.restarts += 1;
    }
    const changes = w.prng.random().uintLessThan(u32, 3);
    for (0..changes) |_| act(w);
    const was_finished = w.sweep.state == .finished;
    w.sweep.tick(&w.storage, now);
    if (w.storage.exchange != null) try runJob(w, now);
    try check(w);
    if (!was_finished and w.sweep.state == .finished) try checkFinished(w);
    if (w.sweep.state == .finished and w.counts.finished_at == 0 and w.tick > calm_from) w.counts.finished_at = w.tick;
}

/// One key file record: key ID `id`, its key every byte `id`.
fn keyRecord(id: u8) [keys_file.record_size]u8 {
    assert(id > 0);
    var record: [keys_file.record_size]u8 = @splat(id);
    record[0] = id;
    return record;
}

fn setUp(w: *Workload, seed: u64) !void {
    w.prng = .init(seed);
    w.random = .{ .prng = .init(seed ^ 0x5eed) };
    const one = keyRecord(1);
    try Keys.parse(&one, &w.previous);
    var file: [2 * keys_file.record_size]u8 = undefined;
    const two = keyRecord(2);
    @memcpy(file[0..keys_file.record_size], &two);
    @memcpy(file[keys_file.record_size..], &one);
    try Keys.parse(&file, &w.rotated);
    w.versions = 0;
    w.tick = 0;
    w.counts = .{};
    w.storage = .{};
    w.answer = .{};
    // Before the rotation: every token, most confirmed addresses and some pending ones,
    // all under the previous key.
    w.tokens = @splat(.{});
    w.confirmed = @splat(.{});
    w.pending = @splat(.{});
    w.hooks = @splat(.{});
    w.read_token = @splat(0);
    for (0..characters_max) |at| give(w, &w.previous, .tokens, @intCast(at));
    for (0..users_max) |at| {
        if (w.percent(80)) give(w, &w.previous, .confirmed, @intCast(at));
        if (w.percent(70)) give(w, &w.previous, .pending, @intCast(at));
        if (w.percent(50)) give(w, &w.previous, .hooks, @intCast(at));
    }
    w.sweep = Sweep.init(&w.random, &w.rotated, interval_ns);
}

fn runOnce(seed: u64, w: *Workload) Error!Counts {
    setUp(w, seed) catch return error.InvariantBroken;
    while (w.tick < ticks_total) try step(w);
    // Once calm, the sweep finished within its bound, and nothing is left under key 1.
    if (w.counts.finished_at == 0 or w.counts.finished_at > calm_from + calm_ticks_max) return error.InvariantBroken;
    if (w.sweep.unopened_total != 0 or w.sweep.state != .finished) return error.InvariantBroken;
    try checkFinished(w);
    return w.counts;
}

pub fn run(seed: u64) Error!Counts {
    // The workload holds every sealed value: keep it off the stack.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    return counts;
}
