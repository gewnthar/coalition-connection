//! Workload for the price read (src/esi/industry_sweep.zig): the real read and parsers
//! against a scripted ESI and a model database.
//!
//! ESI's prices and cost indexes each have a version; an answer's rows and ETag follow
//! from its version alone, so the rows a version names are always known. Each step a
//! version may move. Each request may find ESI down, a status of 500, an answer cut
//! short, a 304 when the ETag sent is the current one, or the whole answer. The model
//! keeps every stored row under its answer number, applies a batch only when its job
//! commits, and may refuse one. The server may restart at any step: the read starts
//! over, and a store job in flight commits or not.
//!
//! Invariant, after every step: for each kind that has one, the answer `industry_reads`
//! points at holds exactly the rows of one version, and its ETag is that version's. With
//! faults off, the next round leaves both kinds at their current version. Every loop is
//! bounded; a seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const esi = cc.esi;
const queue = esi.queue;
const industry = esi.industry;
const industry_store = esi.industry_store;
const sweep_type = esi.industry_sweep;
const Kind = industry.Kind;

pub const Error = error{ InvariantBroken, OutOfBounds };

pub const Counts = struct {
    steps: u64 = 0,
    versions: u64 = 0,
    rounds: u64 = 0,
    stored: u64 = 0,
    unchanged: u64 = 0,
    down: u64 = 0,
    status_500: u64 = 0,
    cut: u64 = 0,
    store_failures: u64 = 0,
    restarts: u64 = 0,
    restarts_committed: u64 = 0,
    checks: u64 = 0,
    trace: u64 = 0xcbf29ce484222325,
};

const steps_max: u32 = 4_000;
/// Rows of an answer: enough that prices take two or three batches.
const prices_rows_base: u32 = 1_500;
const systems_rows_base: u32 = 120;
const rows_spread: u32 = 1_200;
/// A cost index row at its longest, with three activities, is some 150 bytes.
const body_size_max: u32 = 160 * (prices_rows_base + rows_spread) + 64;

fn mix(trace: *u64, value: u64) void {
    trace.* = (trace.* ^ value) *% 0x100000001b3;
}

fn rowCount(kind: Kind, version: u32) u32 {
    const base = if (kind == .prices) prices_rows_base else systems_rows_base;
    return base + (version *% 2654435761) % rows_spread;
}

/// Row `at` of `kind`'s answer at `version`: IDs ascending; each value there or missing.
fn rowAt(version: u32, at: u32) industry.Row {
    const missing_first = (version + at) % 7 == 0;
    const missing_second = (version * 3 + at) % 11 == 0;
    return .{
        .id = 1 + at * 3 + version % 3,
        .first = if (missing_first) null else @as(f64, @floatFromInt(version + at)) / 4,
        .second = if (missing_second) null else @as(f64, @floatFromInt(at % 100)) / 1000,
    };
}

/// A digest of rows, the same for the same rows in the same order.
fn digestRows(rows: []const industry.Row) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (rows) |row| {
        mix(&hash, row.id);
        mix(&hash, if (row.first) |value| @bitCast(value) else 1);
        mix(&hash, if (row.second) |value| @bitCast(value) else 2);
    }
    return hash;
}

fn versionDigest(kind: Kind, version: u32) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (0..rowCount(kind, version)) |at| {
        const row = rowAt(version, @intCast(at));
        mix(&hash, row.id);
        mix(&hash, if (row.first) |value| @bitCast(value) else 1);
        mix(&hash, if (row.second) |value| @bitCast(value) else 2);
    }
    return hash;
}

const Pointer = struct { answer: u64 = 0, version: u32 = 0, digest: u64 = 0, count: u32 = 0 };

/// The database: each kind's answers stored, and the one `industry_reads` points at.
const Model = struct {
    pointer: [industry.kind_count]Pointer = @splat(.{}),
    /// The rows of each kind's last answer, as batches committed them, to be digested.
    rows: [industry.kind_count][industry.prices_max]industry.Row = undefined,
    rows_answer: [industry.kind_count]u64 = @splat(0),
    rows_len: [industry.kind_count]u32 = @splat(0),
    max_answer: [industry.kind_count]u64 = @splat(0),
    /// A batch Postgres would refuse: under an older answer's number, or repeating an ID.
    broken: bool = false,
};

const Pending = struct { job: industry_store.Job };

const Store = struct {
    model: *Model,
    random: std.Random,
    pending: ?Pending = null,
    /// The batch's rows, copied: the read may reuse its own.
    copy: [industry.batch_rows_max]industry.Row = undefined,
    etag: [64]u8 = undefined,
    etag_len: u32 = 0,

    pub fn submit(self: *Store, job: industry_store.Job, now: u64) error{Busy}!void {
        assert(now > 0);
        if (self.pending != null) return error.Busy;
        var held = job;
        if (job == .batch) {
            assert(job.batch.rows.len <= industry.batch_rows_max);
            @memcpy(self.copy[0..job.batch.rows.len], job.batch.rows);
            held.batch.rows = self.copy[0..job.batch.rows.len];
            self.etag_len = 0;
            if (job.batch.etag) |etag| {
                @memcpy(self.etag[0..etag.len], etag);
                self.etag_len = @intCast(etag.len);
            }
        }
        self.pending = .{ .job = held };
    }

    fn finish(self: *Store, commit: bool) industry_store.StoreError!u32 {
        const pending = self.pending.?;
        self.pending = null;
        if (!commit) return error.StoreFailed;
        switch (pending.job) {
            .state => |states| {
                for (states, 0..) |*stored, k| {
                    const pointer = self.model.pointer[k];
                    stored.* = .{ .next_fetch = self.model.max_answer[k] + 1 };
                    if (pointer.answer == 0) continue;
                    const text = std.fmt.bufPrint(&stored.etag, "\"v{d}\"", .{pointer.version}) catch unreachable;
                    stored.etag_len = @intCast(text.len);
                }
                return industry.kind_count;
            },
            .batch => |batch| {
                self.apply(batch);
                return 1;
            },
        }
    }

    fn apply(self: *Store, batch: industry_store.Batch) void {
        const k = @backingInt(batch.kind);
        const m = self.model;
        assert(batch.fetch >= 1 and batch.rows.len >= 1);
        // A new answer's number is above every stored one: rows are only ever inserted.
        if (batch.fetch < m.max_answer[k]) m.broken = true;
        if (batch.fetch == m.max_answer[k] and m.rows_answer[k] != batch.fetch) m.broken = true;
        m.max_answer[k] = @max(m.max_answer[k], batch.fetch);
        if (m.rows_answer[k] != batch.fetch) {
            m.rows_answer[k] = batch.fetch;
            m.rows_len[k] = 0;
        }
        const at = m.rows_len[k];
        @memcpy(m.rows[k][at..][0..batch.rows.len], batch.rows);
        m.rows_len[k] += @intCast(batch.rows.len);
        // The key (answer, ID): IDs within an answer never repeat, so they ascend.
        for (m.rows[k][@max(at, 1)..m.rows_len[k]], @max(at, 1)..) |row, n| {
            if (m.rows[k][n - 1].id >= row.id) m.broken = true;
        }
        if (!batch.last) return;
        // The last batch: the answer becomes the one read, under its ETag's version.
        const etag = self.etag[0..self.etag_len];
        const version = std.fmt.parseInt(u32, etag[2 .. etag.len - 1], 10) catch 0;
        m.pointer[k] = .{ .answer = batch.fetch, .version = version, .digest = digestRows(m.rows[k][0..m.rows_len[k]]), .count = m.rows_len[k] };
    }
};

/// Makes the real queue's checks: a release is only for an answer that held a response.
const Esi = struct {
    out: ?queue.Request = null,
    responded: bool = false,
    etag: [64]u8 = undefined,
    generation: u32 = 0,

    pub fn enqueue(self: *Esi, request: queue.Request, now: u64) queue.EnqueueError!queue.Ticket {
        assert(now > 0);
        // The real queue's checks, through the same call.
        try esi.route.check(request.params);
        assert(self.out == null);
        var held = request;
        if (request.params.etag) |etag| {
            @memcpy(self.etag[0..etag.len], etag);
            held.params.etag = self.etag[0..etag.len];
        }
        self.out = held;
        self.generation += 1;
        return .{ .index = 0, .generation = @intCast(self.generation) };
    }

    pub fn release(self: *Esi, ticket: queue.Ticket) void {
        assert(ticket.index == 0);
        assert(self.out == null and self.responded);
        self.responded = false;
    }
};

const Workload = struct {
    random: std.Random,
    faults: bool = true,
    now: u64 = 1,
    versions: [industry.kind_count]u32 = @splat(1),
    model: Model = .{},
    store: Store = undefined,
    esi: Esi = .{},
    sweep: sweep_type.Sweep(Store, Esi) = undefined,
    body: [body_size_max]u8 = undefined,
    counts: Counts = .{},
};

fn writeAnswer(w: *Workload, kind: Kind, version: u32) Error![]const u8 {
    var writer: std.Io.Writer = .fixed(&w.body);
    writer.writeByte('[') catch return error.OutOfBounds;
    const count = rowCount(kind, version);
    // Written in reverse, so the read's sort is exercised.
    for (0..count) |n| {
        const row = rowAt(version, @intCast(count - 1 - n));
        if (n > 0) writer.writeByte(',') catch return error.OutOfBounds;
        if (kind == .prices) {
            writer.print("{{\"type_id\":{d}", .{row.id}) catch return error.OutOfBounds;
            if (row.first) |value| writer.print(",\"average_price\":{e}", .{value}) catch return error.OutOfBounds;
            if (row.second) |value| writer.print(",\"adjusted_price\":{e}", .{value}) catch return error.OutOfBounds;
            writer.writeByte('}') catch return error.OutOfBounds;
        } else {
            writer.print("{{\"solar_system_id\":{d},\"cost_indices\":[{{\"activity\":\"copying\",\"cost_index\":1}}", .{row.id}) catch return error.OutOfBounds;
            if (row.first) |value| writer.print(",{{\"activity\":\"manufacturing\",\"cost_index\":{e}}}", .{value}) catch return error.OutOfBounds;
            if (row.second) |value| writer.print(",{{\"activity\":\"reaction\",\"cost_index\":{e}}}", .{value}) catch return error.OutOfBounds;
            writer.writeAll("]}") catch return error.OutOfBounds;
        }
    }
    writer.writeByte(']') catch return error.OutOfBounds;
    return writer.buffered();
}

/// Answers the request out, if any, as its fate draws.
fn serve(w: *Workload) Error!void {
    const request = w.esi.out orelse return;
    w.esi.out = null;
    const kind: Kind = if (request.params.route == .market_prices) .prices else .systems;
    const version = w.versions[@backingInt(kind)];
    var etag_text: [32]u8 = undefined;
    const etag = std.fmt.bufPrint(&etag_text, "\"v{d}\"", .{version}) catch return error.OutOfBounds;
    const ticket: queue.Ticket = .{ .index = 0, .generation = @intCast(w.esi.generation) };
    const fate = if (w.faults) w.random.uintLessThan(u8, 10) else 9;
    mix(&w.counts.trace, fate);
    if (fate == 0) {
        w.counts.down += 1;
        w.esi.responded = false;
        return w.sweep.onAnswer(.{ .tag = sweep_type.esi_tag, .ticket = ticket, .result = error.DeadlinePassed }, w.now);
    }
    var status: u16 = 200;
    var body = try writeAnswer(w, kind, version);
    if (fate == 1) {
        status = 500;
        w.counts.status_500 += 1;
    } else if (fate == 2) {
        body = body[0..w.random.uintLessThan(usize, body.len)];
        w.counts.cut += 1;
    } else if (request.params.etag != null and std.mem.eql(u8, request.params.etag.?, etag)) {
        status = 304;
        body = "";
    }
    const response: esi.answer.Response = .{ .status = status, .body = body, .headers = .{ .etag = etag } };
    w.esi.responded = true;
    w.sweep.onAnswer(.{ .tag = sweep_type.esi_tag, .ticket = ticket, .result = response }, w.now);
}

fn check(w: *Workload) Error!void {
    w.counts.checks += 1;
    if (w.model.broken) {
        std.debug.print("sim industry: a batch reused an answer's number or repeated an ID\n", .{});
        return error.InvariantBroken;
    }
    for (std.enums.values(Kind)) |kind| {
        const pointer = w.model.pointer[@backingInt(kind)];
        if (pointer.answer == 0) continue;
        if (pointer.count != rowCount(kind, pointer.version) or pointer.digest != versionDigest(kind, pointer.version)) {
            std.debug.print("sim industry: {s} points at answer {d}, which isn't version {d} whole\n", .{ kind.name(), pointer.answer, pointer.version });
            return error.InvariantBroken;
        }
    }
}

fn restart(w: *Workload) void {
    w.counts.restarts += 1;
    if (w.store.pending) |pending| {
        // The job in flight commits or not; the read never hears.
        if (w.random.boolean() and pending.job == .batch) {
            w.store.apply(pending.job.batch);
            w.counts.restarts_committed += 1;
        }
        w.store.pending = null;
    }
    w.esi.out = null;
    fold(w);
    w.sweep.init(&w.store, &w.esi, w.now);
}

fn fold(w: *Workload) void {
    const c = &w.sweep.counts;
    w.counts.rounds += c.rounds;
    w.counts.stored += c.stored;
    w.counts.unchanged += c.unchanged;
}

fn step(w: *Workload) Error!void {
    w.counts.steps += 1;
    switch (if (w.faults) w.random.uintLessThan(u8, 100) else 99) {
        0...2 => {
            const kind: Kind = if (w.random.boolean()) .prices else .systems;
            w.versions[@backingInt(kind)] += 1;
            w.counts.versions += 1;
        },
        3 => restart(w),
        4...9 => if (w.store.pending != null) restart(w),
        else => {},
    }
    if (w.sweep.phase == .idle) w.now = @max(w.now, w.sweep.next_at);
    w.now += std.time.ns_per_s;
    w.sweep.tick(w.now);
    if (w.store.pending != null) {
        const commit = !w.faults or w.random.uintLessThan(u8, 10) != 0;
        if (!commit) w.counts.store_failures += 1;
        w.sweep.onStored(w.store.finish(commit), w.now);
    }
    try serve(w);
    try check(w);
    mix(&w.counts.trace, @backingInt(w.sweep.phase));
    mix(&w.counts.trace, w.model.pointer[0].answer);
}

/// With faults off, the next round must leave both kinds at their current version.
fn settle(w: *Workload) Error!void {
    w.faults = false;
    var steps: u32 = 0;
    while (steps < steps_max and w.sweep.phase != .idle) : (steps += 1) try step(w);
    if (w.sweep.phase != .idle) return error.InvariantBroken;
    w.sweep.next_at = w.now;
    const rounds = w.sweep.counts.rounds;
    steps = 0;
    while (steps < steps_max) : (steps += 1) {
        try step(w);
        if (w.sweep.phase == .idle and w.sweep.counts.rounds > rounds) break;
    } else return error.InvariantBroken;
    for (std.enums.values(Kind)) |kind| {
        if (w.model.pointer[@backingInt(kind)].version != w.versions[@backingInt(kind)]) {
            std.debug.print("sim industry: after a whole round {s} isn't at v{d}\n", .{ kind.name(), w.versions[@backingInt(kind)] });
            return error.InvariantBroken;
        }
    }
}

pub fn run(seed: u64) Error!Counts {
    const static = struct {
        var workload: Workload = undefined;
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0x1d57_0000_1d57_0000);
    const w = &static.workload;
    w.* = .{ .random = prng.random() };
    w.store = .{ .model = &w.model, .random = w.random };
    w.sweep.init(&w.store, &w.esi, w.now);
    var steps: u32 = 0;
    while (steps < steps_max) : (steps += 1) try step(w);
    try settle(w);
    fold(w);
    assert(w.counts.steps >= steps_max);
    return w.counts;
}
