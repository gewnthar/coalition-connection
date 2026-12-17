//! Postgres migration workload for the simulation run.
//!
//! Many databases start empty, and each is booted again and again until the real migrator
//! (src/pg/migrate.zig) has brought it to the newest of four migrations. A scripted
//! Postgres holds each database's schema version and how often each step committed, and
//! reads every query the migrator writes: it must be the table's creation, the read back,
//! or exactly the step after the database's version. Then the server draws what happens:
//! the step commits and is answered; the server refuses it and rolls it back; or the
//! connection is lost, before the commit or just after it, so the boot ends with no answer
//! and the next boot must find out from the database what happened. The table's creation
//! and the read may be lost too, or refused. Some boots run an older binary, which knows only the
//! first two migrations: on a database already past them it must stop with SchemaNewer
//! and send no step at all. Some boots on a database past the second migration run an
//! edited binary, whose second migration's SQL differs from the one applied: the read
//! reports it, and the boot must stop with StepChanged, naming it, and send no step.
//! Answers arrive a drawn number of bytes at a time, so messages split at every byte.
//!
//! Checked as the run goes:
//!   - each boot sends the table's creation, then the read, then steps, in that order;
//!   - no step is ever sent twice for one database, and none is skipped;
//!   - a refused step reports the server's SQLSTATE and the version before it;
//!   - a finished migration reports the version the database holds, the binary's own;
//!   - an older binary on a newer database stops at the read, and touches nothing;
//!   - an edited binary stops at the read, naming the changed step, and touches nothing.
//! At the end every database is at the newest version with each step committed exactly
//! once, and a boot that started from that state sent no step.
//!
//! Each boot's end folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const wire = cc.pg.wire;
const migrate = cc.pg.migrate;

pub const Error = error{InvariantBroken};

const list = [_]migrate.Migration{
    .{ .version = 1, .sql = "CREATE TABLE pilots (id int8 PRIMARY KEY)" },
    .{ .version = 2, .sql = "ALTER TABLE pilots ADD COLUMN name text NOT NULL DEFAULT ''" },
    .{ .version = 3, .sql = "CREATE INDEX pilots_by_name ON pilots (name);\nCREATE TABLE notes (body text)" },
    .{ .version = 4, .sql = "ALTER TABLE notes ADD COLUMN pilot int8 REFERENCES pilots (id) -- last" },
};
const Newest = migrate.Migrator(&list);
const Older = migrate.Migrator(list[0..2]);
/// The newest list with the second migration's SQL changed after it was applied.
const edited_version: u32 = 2;
const edited = [_]migrate.Migration{
    list[0],
    .{ .version = edited_version, .sql = list[1].sql ++ " -- edited" },
    list[2],
    list[3],
};
const Edited = migrate.Migrator(&edited);

/// Databases the run migrates, and the most boots one may take.
const databases: u32 = 300;
const boots_max: u32 = 64;
/// Queries one boot can send: the table, the read, and a step per migration.
const queries_max: u32 = 2 + list.len;
/// Most answer bytes that arrive at once.
const chunk_max: u32 = 24;
/// Percent of boots that run the older binary.
const older_percent: u32 = 20;
/// Percent of the other boots, on a database past the edited step, that run the edited
/// binary.
const edited_percent: u32 = 10;
/// Percent of the table's creation or the read lost with no answer.
const lost_percent: u32 = 4;
/// Percent of steps refused, lost before their commit, and lost just after it.
const refused_percent: u32 = 6;
const lost_before_percent: u32 = 8;
const lost_after_percent: u32 = 8;
/// The SQLSTATE a refused step carries, and the one a refused creation or read carries.
const refused_sqlstate = "42P07";
const denied_sqlstate = "42501";

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

pub const Counts = struct {
    boots: u64 = 0,
    older_boots: u64 = 0,
    edited_boots: u64 = 0,
    migrated: u64 = 0,
    newer_refused: u64 = 0,
    changed_refused: u64 = 0,
    steps_sent: u64 = 0,
    committed: u64 = 0,
    refused: u64 = 0,
    lost_before: u64 = 0,
    lost_after: u64 = 0,
    lost_other: u64 = 0,
    denied: u64 = 0,
    bytes: u64 = 0,
    trace: u64 = fnv_offset,
};

/// How one boot ended.
const End = enum(u8) { migrated, refused, newer, changed, lost };

/// One database, as the scripted server holds it.
const Database = struct {
    table: bool = false,
    version: u32 = 0,
    /// How often each step committed.
    commits: [list.len]u32 = @splat(0),
};

const Workload = struct {
    random: std.Random.DefaultPrng,
    counts: Counts,
    request: [2048]u8,
    answer: [2048]u8,
    /// The queries this boot has sent so far: the creation is 0, the read 1, steps after.
    sent: u32,
    /// The SQLSTATE the server last refused a query with.
    refusal: ?*const [5]u8,
};

/// True on `chance` percent of draws. Every caller names its chance at compile time, so the
/// check runs there: 0 or 100 would leave one of the caller's branches never drawn.
fn percent(w: *Workload, comptime chance: u32) bool {
    comptime assert(chance > 0 and chance < 100);
    assert(w.counts.boots <= databases * boots_max);
    return w.random.random().uintLessThan(u32, 100) < chance;
}

fn fold(w: *Workload, value: u64) void {
    assert(w.counts.boots > 0);
    const before = w.counts.trace;
    w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
    assert(w.counts.trace != before or value == 0);
}

/// Backend messages built into the workload's answer buffer.
const Answer = struct {
    buffer: *[2048]u8,
    length: u32 = 0,

    fn message(self: *Answer, kind: u8, body: []const u8) void {
        assert(self.length + 5 + body.len <= self.buffer.len);
        assert(kind != 0);
        self.buffer[self.length] = kind;
        std.mem.writeInt(i32, self.buffer[self.length + 1 ..][0..4], @intCast(body.len + 4), .big);
        @memcpy(self.buffer[self.length + 5 ..][0..body.len], body);
        self.length += @intCast(5 + body.len);
    }

    /// The read's answer: one row, the version as both the highest and the count, and the
    /// step whose recorded hash differs, if any.
    fn read(self: *Answer, version: u32, changed: ?u32) void {
        assert(version <= list.len);
        assert(changed == null or changed.? <= version);
        const column = "\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00";
        const first = "max" ++ column ++ "\x00\x00\x00\x17" ++ "\x00\x04" ++ "\xff\xff\xff\xff" ++ "\x00\x01";
        const second = "count" ++ column ++ "\x00\x00\x00\x14" ++ "\x00\x08" ++ "\xff\xff\xff\xff" ++ "\x00\x01";
        const third = "min" ++ column ++ "\x00\x00\x00\x17" ++ "\x00\x04" ++ "\xff\xff\xff\xff" ++ "\x00\x01";
        var row: [2 + 4 + 4 + 4 + 8 + 4 + 4]u8 = undefined;
        std.mem.writeInt(i16, row[0..2], 3, .big);
        std.mem.writeInt(i32, row[2..6], 4, .big);
        std.mem.writeInt(i32, row[6..10], @intCast(version), .big);
        std.mem.writeInt(i32, row[10..14], 8, .big);
        std.mem.writeInt(i64, row[14..22], version, .big);
        var length: u32 = 26;
        if (changed) |step_version| {
            std.mem.writeInt(i32, row[22..26], 4, .big);
            std.mem.writeInt(i32, row[26..30], @intCast(step_version), .big);
            length = 30;
        } else {
            std.mem.writeInt(i32, row[22..26], -1, .big);
        }
        self.message('1', "");
        self.message('2', "");
        self.message('T', "\x00\x03" ++ first ++ second ++ third);
        self.message('D', row[0..length]);
        self.message('C', "SELECT 1\x00");
        self.message('Z', "I");
        assert(self.length > row.len);
    }
};

/// The text of the one Query message `request` holds, or null when it holds something else.
fn queryText(request: []const u8) Error!?[]const u8 {
    assert(request.len > 0);
    if (request[0] != 'Q') return null;
    if (request.len < 6) return error.InvariantBroken;
    const word = std.mem.readInt(i32, request[1..5], .big);
    if (word < 4) return error.InvariantBroken;
    const length: u32 = @intCast(word);
    if (request.len != 1 + length or request[request.len - 1] != 0) return error.InvariantBroken;
    const text = request[5 .. request.len - 1];
    assert(text.len + 6 == request.len);
    return text;
}

/// The read is Parse (with the booting binary's read text), Bind, Describe, Execute and
/// Sync, nothing else.
fn isRead(comptime M: type, request: []const u8) Error!bool {
    assert(request.len > 0);
    if (request[0] != 'P') return false;
    var rest = request;
    for ("PBDES") |kind| {
        if (rest.len < wire.header_size or rest[0] != kind) return error.InvariantBroken;
        const word = std.mem.readInt(i32, rest[1..5], .big);
        if (word < 4 or rest.len < 1 + @as(u32, @intCast(word))) return error.InvariantBroken;
        const length: u32 = @intCast(word);
        if (kind == 'P' and std.mem.find(u8, rest[5 .. 1 + length], M.Read.text) == null) return error.InvariantBroken;
        rest = rest[1 + length ..];
    }
    if (rest.len != 0) return error.InvariantBroken;
    return true;
}

/// The server's side of one query: checks it, draws what happens, and writes the answer.
/// Returns the answer's length, or null when the connection is lost with no answer.
fn serve(comptime M: type, w: *Workload, db: *Database, request: []const u8) Error!?u32 {
    assert(request.len > 0);
    assert(db.version <= list.len);
    var answer: Answer = .{ .buffer = &w.answer };
    const order = w.sent;
    w.sent += 1;
    w.refusal = null;
    if (try isRead(M, request)) {
        if (!db.table or order != 1) return error.InvariantBroken;
        if (percent(w, lost_percent)) return lost(w);
        if (percent(w, lost_percent)) return deny(w, &answer);
        // Only the edited binary's hash differs, and only once its step was applied.
        const changed: ?u32 = if (M == Edited and db.version >= edited_version) edited_version else null;
        answer.read(db.version, changed);
        return answer.length;
    }
    const text = try queryText(request) orelse return error.InvariantBroken;
    if (std.mem.eql(u8, text, M.create_query)) {
        if (order != 0) return error.InvariantBroken;
        if (percent(w, lost_percent)) return lost(w);
        if (percent(w, lost_percent)) return deny(w, &answer);
        if (db.table) answer.message('N', "SNOTICE\x00C42P07\x00Mrelation already exists, skipping\x00\x00");
        db.table = true;
        // The table, the hash column's check and the backfill, each tagged.
        answer.message('C', "CREATE TABLE\x00");
        answer.message('C', "DO\x00");
        answer.message('C', "UPDATE 0\x00");
        answer.message('Z', "I");
        return answer.length;
    }
    // Only the step after the database's version may come: never one again, never a skip,
    // and only after the read.
    if (!db.table or db.version == list.len or order < 2) return error.InvariantBroken;
    if (!std.mem.eql(u8, text, Newest.step_texts[db.version])) return error.InvariantBroken;
    w.counts.steps_sent += 1;
    return step(w, db, &answer);
}

/// Refuses the table's creation or the read, which changes nothing.
fn deny(w: *Workload, answer: *Answer) u32 {
    assert(answer.length == 0);
    assert(w.sent <= 2);
    w.counts.denied += 1;
    w.refusal = denied_sqlstate;
    answer.message('E', "SERROR\x00C" ++ denied_sqlstate ++ "\x00Mpermission denied\x00\x00");
    answer.message('Z', "I");
    return answer.length;
}

fn lost(w: *Workload) ?u32 {
    assert(w.counts.boots > 0);
    w.counts.lost_other += 1;
    assert(w.counts.lost_other <= w.counts.boots);
    return null;
}

/// Draws a step's fate: refused and rolled back, lost before or after its commit, or done.
fn step(w: *Workload, db: *Database, answer: *Answer) ?u32 {
    assert(db.version < list.len);
    assert(answer.length == 0);
    if (percent(w, refused_percent)) {
        w.counts.refused += 1;
        w.refusal = refused_sqlstate;
        answer.message('E', "SERROR\x00C" ++ refused_sqlstate ++ "\x00Mrelation already exists\x00\x00");
        answer.message('Z', "I");
        return answer.length;
    }
    if (percent(w, lost_before_percent)) {
        w.counts.lost_before += 1;
        return null;
    }
    db.commits[db.version] += 1;
    db.version += 1;
    w.counts.committed += 1;
    if (percent(w, lost_after_percent)) {
        w.counts.lost_after += 1;
        return null;
    }
    answer.message('C', "CREATE TABLE\x00");
    answer.message('C', "INSERT 0 1\x00");
    answer.message('Z', "I");
    return answer.length;
}

/// One boot of a binary built with `M`'s migrations, until it finishes, stops or loses
/// its connection.
fn boot(comptime M: type, w: *Workload, db: *Database) Error!End {
    assert(db.version <= list.len);
    assert(M.version_latest <= list.len);
    var writer: wire.Writer = .init(&w.request);
    var m = M.start(&writer) catch return error.InvariantBroken;
    w.sent = 0;
    for (0..queries_max) |_| {
        const request = writer.written();
        if (request.len == 0) return error.InvariantBroken;
        const before = db.version;
        const length = try serve(M, w, db, request) orelse return .lost;
        writer = .init(&w.request);
        const result = deliver(M, w, &m, &writer, length) catch |err| switch (err) {
            error.MigrationFailed => {
                const failed = m.failed orelse return error.InvariantBroken;
                const refusal = w.refusal orelse return error.InvariantBroken;
                if (!std.mem.eql(u8, &failed, refusal)) return error.InvariantBroken;
                if (db.version != before) return error.InvariantBroken;
                // A refused step leaves the version the read gave; a refused creation or
                // read comes before the migrator knows one.
                const known = if (refusal == refused_sqlstate) before else 0;
                if (m.version != known) return error.InvariantBroken;
                return .refused;
            },
            error.SchemaNewer => {
                if (db.version <= M.version_latest or m.phase != .reading) return error.InvariantBroken;
                return .newer;
            },
            error.StepChanged => {
                if (M != Edited or db.version != before or db.version < edited_version) return error.InvariantBroken;
                if (m.changed != edited_version or m.version != 0 or m.phase != .reading) return error.InvariantBroken;
                return .changed;
            },
            else => return error.InvariantBroken,
        };
        if (result) |version| {
            if (version != db.version or version != M.version_latest) return error.InvariantBroken;
            return .migrated;
        }
    }
    return error.InvariantBroken;
}

/// Hands the migrator the answer a few bytes at a time. Returns the version when it
/// finished, or null when it wrote its next query.
fn deliver(comptime M: type, w: *Workload, m: *M, writer: *wire.Writer, length: u32) migrate.Error!?u32 {
    assert(length > 0 and length <= w.answer.len);
    assert(writer.written().len == 0);
    var delivered: u32 = 0;
    var decoded: u32 = 0;
    while (decoded < length) {
        delivered = @min(length, delivered + 1 + w.random.random().uintLessThan(u32, chunk_max));
        w.counts.bytes += delivered - decoded;
        for (0..length) |_| {
            const frame = wire.decodeFrame(w.answer[decoded..delivered]) catch |err| switch (err) {
                error.Incomplete => break,
                // The scripted server writes only whole, well-formed messages.
                else => return error.UnexpectedMessage,
            };
            decoded += frame.consumed;
            switch (try m.receive(frame, writer)) {
                .pending => {},
                .done => |version| return if (decoded == length) version else error.UnexpectedMessage,
            }
        }
    }
    // A query ended with ReadyForQuery, the last message, so the next one is written.
    assert(decoded == length);
    if (writer.written().len == 0) return error.UnexpectedMessage;
    return null;
}

/// Boots one database until the newest binary has migrated it, then once more, which must
/// send no step.
fn migrateOne(w: *Workload, index: u32) Error!void {
    var db: Database = .{};
    for (0..boots_max) |_| {
        w.counts.boots += 1;
        const older = percent(w, older_percent);
        const edit = !older and db.version >= edited_version and percent(w, edited_percent);
        const end = if (older) try boot(Older, w, &db) else if (edit) try boot(Edited, w, &db) else try boot(Newest, w, &db);
        if (older) w.counts.older_boots += 1;
        if (edit) w.counts.edited_boots += 1;
        if (end == .newer) w.counts.newer_refused += 1;
        if (end == .changed) w.counts.changed_refused += 1;
        // The edited binary never gets past the read.
        if (edit and (end == .migrated or end == .newer)) return error.InvariantBroken;
        fold(w, (@as(u64, index) << 16) | (@as(u64, db.version) << 8) | (@as(u64, @intFromBool(edit)) << 5) |
            (@as(u64, @intFromBool(older)) << 4) | @backingInt(end));
        if (end == .migrated and !older) break;
    } else return error.InvariantBroken;
    w.counts.migrated += 1;
    for (db.commits) |commits| if (commits != 1) return error.InvariantBroken;
    const sent = w.counts.steps_sent;
    w.counts.boots += 1;
    for (0..boots_max) |_| {
        switch (try boot(Newest, w, &db)) {
            .migrated => break,
            .lost => {},
            // Only the creation or the read may be refused now: no step is sent.
            .refused => if (w.refusal != denied_sqlstate) return error.InvariantBroken,
            .newer, .changed => return error.InvariantBroken,
        }
    } else return error.InvariantBroken;
    if (w.counts.steps_sent != sent or db.version != list.len) return error.InvariantBroken;
}

fn runOnce(seed: u64, w: *Workload) Error!Counts {
    w.random = .init(seed ^ 0x6d6967726174696f);
    w.counts = .{};
    w.sent = 0;
    w.refusal = null;
    for (0..databases) |index| try migrateOne(w, @intCast(index));
    const c = w.counts;
    if (c.migrated != databases or c.committed != databases * list.len) return error.InvariantBroken;
    // The run must reach the changed-step refusal, and only edited boots may.
    if (c.changed_refused == 0 or c.changed_refused > c.edited_boots) return error.InvariantBroken;
    assert(c.boots >= 2 * databases);
    assert(c.steps_sent >= c.committed);
    return c;
}

/// Runs the workload twice with the same seed and checks that both runs did the same
/// thing, count for count.
pub fn run(seed: u64) Error!Counts {
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    assert(counts.migrated == databases);
    return counts;
}
