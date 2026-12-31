//! Workload for the static data loader (src/sde/loader.zig): the real loader, stream and
//! readers against a scripted export and a scripted store.
//!
//! The export has a release and a version per table; a table's records follow from its
//! version alone, so the set a version names is always known. Each step the export may
//! move to a new release, changing some tables and keeping others (now and then blueprints
//! alone, whose batches are smaller); and each download may
//! find the host down, come cut short, hold a bad record, or come whole. A table's address
//! mostly redirects to its file, as CCP's does, and now and then answers itself. The store keeps
//! each table's rows with the release that wrote them, applies a batch only when its job
//! commits, and may refuse one. The server may restart at any step: the loader starts
//! over, and a store job in flight commits or not.
//!
//! The worker's side runs inline: when the stream hands a batch over, the loop's side
//! ticks until it is taken, as the two threads would take turns.
//!
//! Invariant, after every step: a table marked loaded at a version holds exactly that
//! version's records, no more and no fewer. Every loop is bounded; a seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const sde = cc.sde;
const tls = cc.net.tls;
const Table = sde.tables.Table;
const table_count = sde.tables.count;

pub const Error = error{ InvariantBroken, OutOfBounds };

pub const Counts = struct {
    steps: u64 = 0,
    releases: u64 = 0,
    blueprints_alone: u64 = 0,
    looks: u64 = 0,
    unchanged: u64 = 0,
    tables_loaded: u64 = 0,
    host_down: u64 = 0,
    cut: u64 = 0,
    bad_record: u64 = 0,
    store_failures: u64 = 0,
    failures: u64 = 0,
    restarts: u64 = 0,
    restarts_committed: u64 = 0,
    checks: u64 = 0,
    trace: u64 = 0xcbf29ce484222325,
};

const steps_max: u32 = 3000;
/// The most records a table holds here: past one batch, so every load takes several.
const records_max: u32 = 400;
const id_space: u32 = 4096;
/// A record at its longest: a blueprint with one activity, some 240 bytes.
const body_size_max: u32 = records_max * 256 + 1024;
const second_ns: u64 = std.time.ns_per_s;

fn mix(trace: *u64, value: u64) void {
    trace.* = (trace.* ^ value) *% 0x100000001b3;
}

/// The records version `version` of a table holds: a count and a run of IDs that move with
/// the version, so a new version adds some and drops others.
fn recordCount(table: Table, version: u32) u32 {
    const value = (version *% 2654435761 +% @as(u32, @backingInt(table)) *% 40503) % records_max;
    assert(value < records_max);
    return 1 + value;
}

fn recordId(version: u32, at: u32) u32 {
    const id = 1 + (version % 64) * 3 + at * 2;
    assert(id < id_space);
    return id;
}

/// The export: the current and the previous release (CCP keeps both), with each table's
/// version in each.
const Export = struct {
    release: u32 = 1,
    versions: [table_count]u32 = @splat(1),
    previous: [table_count]u32 = @splat(1),

    /// Moves to a new release; returns whether it changed blueprints alone.
    fn newRelease(self: *Export, random: std.Random) bool {
        self.previous = self.versions;
        self.release += 1;
        if (random.uintLessThan(u8, 4) == 0) {
            self.versions[@backingInt(Table.blueprints)] += 1;
            return true;
        }
        for (&self.versions) |*version| {
            if (random.boolean()) version.* += 1;
        }
        assert(self.release > 1);
        return false;
    }

    fn versionAt(self: *const Export, release: u32, table: Table) ?u32 {
        assert(release > 0);
        if (release == self.release) return self.versions[@backingInt(table)];
        if (release + 1 == self.release) return self.previous[@backingInt(table)];
        return null;
    }
};

/// The store's tables, as Postgres would keep them.
const Model = struct {
    present: [table_count][id_space]bool = @splat(@splat(false)),
    release: [table_count][id_space]u32 = @splat(@splat(0)),
    noted: [table_count]u32 = @splat(0),
    noted_text: [table_count]sde.index.Token = @splat(.{}),
    /// A version was noted while the table held other rows than that version's.
    broken: bool = false,

    /// Whether table `t` holds exactly version `version`'s records.
    fn holds(self: *const Model, table: Table, version: u32) bool {
        assert(version > 0);
        var expected: [id_space]bool = @splat(false);
        for (0..recordCount(table, version)) |at| expected[recordId(version, @intCast(at))] = true;
        return std.mem.eql(bool, &expected, &self.present[@backingInt(table)]);
    }
};

const Pending = struct {
    job: enum { versions, batch },
    table: Table = .types,
    ids: [sde.store.batch_rows_max]u32 = undefined,
    count: u32 = 0,
    last: bool = false,
    release: u32 = 0,
    version: u32 = 0,
    versions: ?*[table_count]sde.index.Token = null,
};

fn parseNumber(text: []const u8) u32 {
    assert(text.len > 0);
    const digits = std.mem.trimStart(u8, text, "rv");
    const value = std.fmt.parseInt(u32, digits, 10) catch unreachable; // The sim wrote it.
    assert(value > 0);
    return value;
}

const Store = struct {
    model: *Model,
    pending: ?Pending = null,
    random: std.Random,

    pub fn submit(self: *Store, job: sde.store.Job, now: u64) error{Busy}!void {
        assert(now > 0);
        if (self.pending != null) return error.Busy;
        switch (job) {
            .versions => |versions| self.pending = .{ .job = .versions, .versions = versions },
            .batch => |batch| {
                assert(batch.rows.len <= batch.table.batchRows());
                var pending: Pending = .{ .job = .batch, .table = batch.table, .count = @intCast(batch.rows.len), .last = batch.last };
                pending.release = parseNumber(batch.release);
                pending.version = parseNumber(batch.version);
                for (batch.rows, 0..) |row, at| pending.ids[at] = row.id;
                self.pending = pending;
            },
        }
    }

    /// Ends the job in flight: committed or refused.
    fn finish(self: *Store, commit: bool) sde.store.StoreError!u32 {
        const pending = &self.pending.?;
        defer self.pending = null;
        if (!commit) return error.StoreFailed;
        switch (pending.job) {
            .versions => {
                for (pending.versions.?, 0..) |*token, at| {
                    token.* = if (self.model.noted[at] == 0) .{} else self.model.noted_text[at];
                }
                return table_count;
            },
            .batch => self.apply(pending),
        }
        // The real store answers a batch with one row of counts.
        return 1;
    }

    fn apply(self: *Store, pending: *const Pending) void {
        assert(pending.job == .batch);
        assert(pending.count <= pending.table.batchRows());
        const t = @backingInt(pending.table);
        var in_batch: [id_space]bool = @splat(false);
        for (pending.ids[0..pending.count]) |id| {
            if (id >= id_space) return;
            self.model.present[t][id] = true;
            self.model.release[t][id] = pending.release;
            in_batch[id] = true;
        }
        if (!pending.last) return;
        for (0..id_space) |id| {
            if (self.model.present[t][id] and self.model.release[t][id] != pending.release and !in_batch[id]) {
                self.model.present[t][id] = false;
            }
        }
        self.model.noted[t] = pending.version;
        if (!self.model.holds(pending.table, pending.version)) self.model.broken = true;
        var buffer: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "v{d}", .{pending.version}) catch unreachable;
        self.model.noted_text[t].set(text) catch unreachable;
    }
};

const Fate = enum { whole, host_down, cut, bad_record };

const Out = struct {
    request: ?tls.Request = null,
    done: ?tls.FetchError!u32 = null,

    pub fn submitStream(self: *Out, tag: u64, request: tls.Request) error{PoolFull}!void {
        assert(tag == sde.loader.stream_tag);
        assert(self.request == null and self.done == null);
        request.check();
        self.request = request;
    }

    pub fn nextStreamDone(self: *Out) ?struct { tag: u64, result: tls.FetchError!u32 } {
        const result = self.done orelse return null;
        self.done = null;
        self.request = null;
        return .{ .tag = sde.loader.stream_tag, .result = result };
    }
};

const Loader = sde.loader.Loader(Out, Store);

const Workload = struct {
    random: std.Random,
    counts: Counts = .{},
    now: u64 = second_ns,
    exported: Export = .{},
    model: Model = .{},
    store: Store = undefined,
    out: Out = .{},
    stream: sde.stream.Stream = .{},
    loader: Loader = undefined,
    body: [body_size_max]u8 = undefined,
    reply: [body_size_max + 512]u8 = undefined,
    /// Off for the last stretch: no fault, release or restart, so a look ends whole.
    faults: bool = true,
    window: [std.compress.flate.max_window_len]u8 = undefined,
};

var current: *Workload = undefined;

/// The worker's handoff: the loop's side ticks until the batch is taken or the stream
/// is given up.
fn handoff(stream: *sde.stream.Stream) sde.stream.Error!void {
    const w = current;
    assert(stream == &w.stream);
    if (stream.state.cmpxchgStrong(.filling, .full, .acq_rel, .acquire)) |_| return error.Cancelled;
    var turns: u32 = 0;
    while (turns < 64) : (turns += 1) {
        switch (stream.state.load(.acquire)) {
            .filling => return,
            .cancelled => return error.Cancelled,
            .full => {},
        }
        loopTurn(w);
    }
    return error.Timeout;
}

/// One turn of the loop's side: a store job may end, then the loader ticks.
fn loopTurn(w: *Workload) void {
    assert(w.now > 0);
    // The driver is slow now and then: the job stays in flight a turn.
    const slow = w.faults and w.random.uintLessThan(u8, 4) == 0;
    if (w.store.pending != null and !slow) {
        const commit = !w.faults or w.random.uintLessThan(u8, 40) != 0;
        if (!commit) w.counts.store_failures += 1;
        w.loader.onStored(w.store.finish(commit), w.now);
    }
    w.loader.tick(w.now);
    w.loader.checkInvariants();
}

/// Answers the request out, as the export and the network decide.
fn serve(w: *Workload) Error!void {
    const request = w.out.request orelse return;
    if (w.out.done != null) return;
    const fate: Fate = if (!w.faults) .whole else switch (w.random.uintLessThan(u8, 20)) {
        0 => .host_down,
        1 => .cut,
        2 => .bad_record,
        else => .whole,
    };
    mix(&w.counts.trace, @backingInt(fate));
    if (fate == .host_down) {
        w.counts.host_down += 1;
        w.out.done = error.ConnectFailed;
        return;
    }
    const text = try replyFor(w, request.bytes, fate);
    const sink = request.sink.?;
    var reader: std.Io.Reader = .fixed(text);
    w.out.done = sink.consume(sink.context, &reader);
}

fn pathOf(bytes: []const u8) []const u8 {
    assert(std.mem.startsWith(u8, bytes, "GET "));
    const end = std.mem.findScalarPos(u8, bytes, 4, ' ').?;
    assert(end > 4);
    return bytes[4..end];
}

fn replyFor(w: *Workload, bytes: []const u8, fate: Fate) Error![]const u8 {
    const path = pathOf(bytes);
    var writer: std.Io.Writer = .fixed(&w.reply);
    if (std.mem.eql(u8, path, sde.index.latest_path)) {
        writer.print("HTTP/1.1 302 Found\r\nLocation: /tranquility/{d}/\r\n\r\n", .{w.exported.release}) catch return error.OutOfBounds;
        return writer.buffered();
    }
    // A file is /blobs/<release>/<table>.jsonl here, so it says what it holds.
    const is_file = std.mem.startsWith(u8, path, sde.index.files_root);
    const under = if (is_file) sde.index.files_root else sde.index.root;
    if (!std.mem.startsWith(u8, path, under)) return error.InvariantBroken;
    var parts = std.mem.splitScalar(u8, path[under.len..], '/');
    const release = std.fmt.parseInt(u32, parts.next().?, 10) catch return error.InvariantBroken;
    const file = parts.next().?;
    if (w.exported.versionAt(release, .types) == null) {
        writer.writeAll("HTTP/1.1 404 Not Found\r\n\r\n") catch return error.OutOfBounds;
        return writer.buffered();
    }
    if (file.len == 0) return indexFor(w, release, bytes, &writer);
    for (std.enums.values(Table)) |table| {
        if (std.mem.startsWith(u8, file, table.file()) and file.len == table.file().len + ".jsonl".len) {
            if (is_file or w.random.uintLessThan(u8, 8) == 0) return tableFor(w, release, table, fate, &writer);
            writer.print("HTTP/1.1 302 Moved Temporarily\r\nLocation: /blobs/{d}/{s}\r\n\r\n", .{ release, file }) catch return error.OutOfBounds;
            return writer.buffered();
        }
    }
    return error.InvariantBroken;
}

fn indexFor(w: *Workload, release: u32, bytes: []const u8, writer: *std.Io.Writer) Error![]const u8 {
    var etag: [16]u8 = undefined;
    const tag = std.fmt.bufPrint(&etag, "\"r{d}\"", .{release}) catch unreachable;
    if (std.mem.find(u8, bytes, tag) != null) {
        writer.writeAll("HTTP/1.1 304 Not Modified\r\n\r\n") catch return error.OutOfBounds;
        return writer.buffered();
    }
    writer.print("HTTP/1.1 200 OK\r\nETag: {s}\r\n\r\n{{\"release\":\"r{d}\",\"tables\":{{", .{ tag, release }) catch return error.OutOfBounds;
    for (std.enums.values(Table), 0..) |table, at| {
        const version = w.exported.versionAt(release, table).?;
        writer.print("{s}\"{s}\":{{\"version\":\"v{d}\",\"jsonl\":{{\"url\":\"{s}.jsonl\"}}}}", .{
            if (at == 0) "" else ",", table.file(), version, table.file(),
        }) catch return error.OutOfBounds;
    }
    writer.writeAll("}}") catch return error.OutOfBounds;
    return writer.buffered();
}

fn tableFor(w: *Workload, release: u32, table: Table, fate: Fate, writer: *std.Io.Writer) Error![]const u8 {
    const version = w.exported.versionAt(release, table).?;
    var body: std.Io.Writer = .fixed(&w.body);
    const count = recordCount(table, version);
    const bad_at = if (fate == .bad_record) w.random.uintLessThan(u32, count) else count;
    for (0..count) |at| {
        if (at == bad_at) body.writeAll("{\"name\":\"no key\"}\n") catch return error.OutOfBounds;
        const id = recordId(version, @intCast(at));
        if (table == .blueprints) {
            // A blueprint as CCP writes one: what it makes from what, and with which skill.
            body.print("{{\"_key\":{d},\"activities\":{{\"manufacturing\":{{\"materials\":[{{\"quantity\":{d},\"typeID\":34}}]," ++
                "\"products\":[{{\"quantity\":1,\"typeID\":{d}}}],\"skills\":[{{\"level\":1,\"typeID\":3380}}],\"time\":600}}}}," ++
                "\"maxProductionLimit\":10}}\n", .{ id, version, id + 1 }) catch return error.OutOfBounds;
        } else if (table == .type_dogma) {
            // A skill's dogma as CCP writes it: its rank and two attributes, as floats.
            body.print("{{\"_key\":{d},\"dogmaAttributes\":[{{\"attributeID\":275,\"value\":{d}.0}},{{\"attributeID\":180,\"value\":165.0}}," ++
                "{{\"attributeID\":181,\"value\":166.0}}]}}\n", .{ id, 1 + version % 16 }) catch return error.OutOfBounds;
        } else {
            body.print("{{\"_key\":{d},\"name\":\"t{d}\"}}\n", .{ id, at }) catch return error.OutOfBounds;
        }
    }
    if (fate == .bad_record) w.counts.bad_record += 1;
    writer.writeAll("HTTP/1.1 200 OK\r\n\r\n") catch return error.OutOfBounds;
    const head = writer.end;
    var compress = std.compress.flate.Compress.init(writer, &w.window, .gzip, .default) catch return error.OutOfBounds;
    compress.writer.writeAll(body.buffered()) catch return error.OutOfBounds;
    compress.finish() catch return error.OutOfBounds;
    if (fate == .cut) {
        w.counts.cut += 1;
        return writer.buffered()[0 .. head + 1 + w.random.uintLessThan(usize, writer.end - head - 1)];
    }
    return writer.buffered();
}

/// No version was ever noted over other rows than its own.
fn check(w: *Workload) Error!void {
    assert(w.counts.steps > 0);
    if (w.model.broken) {
        std.debug.print("sim sde: a table was marked loaded that isn't whole\n", .{});
        return error.InvariantBroken;
    }
    w.counts.checks += 1;
}

/// The loader's counts, kept across restarts.
fn fold(w: *Workload) void {
    const c = &w.loader.counts;
    assert(c.looks >= c.unchanged);
    w.counts.looks += c.looks;
    w.counts.unchanged += c.unchanged;
    w.counts.tables_loaded += c.tables_loaded;
    w.counts.failures += c.failures;
}

fn restart(w: *Workload) void {
    w.counts.restarts += 1;
    fold(w);
    if (w.store.pending) |*pending| {
        // The job in flight commits or not; the loader never hears.
        if (w.random.boolean() and pending.job == .batch) {
            w.store.apply(pending);
            w.counts.restarts_committed += 1;
        }
        w.store.pending = null;
    }
    w.out = .{};
    w.stream = .{ .handoff = handoff };
    w.loader.init(&w.out, &w.store, &w.stream, w.now);
}

fn step(w: *Workload) Error!void {
    w.counts.steps += 1;
    switch (if (w.faults) w.random.uintLessThan(u8, 100) else 99) {
        0...1 => {
            if (w.exported.newRelease(w.random)) w.counts.blueprints_alone += 1;
            w.counts.releases += 1;
            mix(&w.counts.trace, w.exported.release);
        },
        2 => restart(w),
        // A restart is likelier while a batch is in flight, so both of its ends come up.
        3...12 => if (w.store.pending != null and w.store.pending.?.job == .batch) restart(w),
        else => {},
    }
    // Time moves to the loader's next look when it is idle.
    if (w.loader.phase == .idle) w.now = @max(w.now, w.loader.next_at);
    w.now += second_ns;
    try serve(w);
    loopTurn(w);
    try check(w);
    mix(&w.counts.trace, @backingInt(w.loader.phase));
}

/// With faults off, the next look must end whole: every table then holds exactly the
/// current release's version, and is marked so.
fn settle(w: *Workload) Error!void {
    w.faults = false;
    // A look begun with faults on ends first, however it ends.
    var steps: u32 = 0;
    while (steps < 4 * records_max and w.loader.phase != .idle) : (steps += 1) try step(w);
    if (w.loader.phase != .idle) return error.InvariantBroken;
    w.loader.next_at = w.now;
    const failures = w.loader.counts.failures;
    const looks = w.loader.counts.looks;
    steps = 0;
    while (steps < 4 * records_max) : (steps += 1) {
        try step(w);
        if (w.loader.phase == .idle and w.loader.counts.looks > looks) break;
    } else return error.InvariantBroken;
    if (w.loader.counts.failures != failures) return error.InvariantBroken;
    for (std.enums.values(Table)) |table| {
        const version = w.exported.versions[@backingInt(table)];
        if (w.model.noted[@backingInt(table)] != version or !w.model.holds(table, version)) {
            std.debug.print("sim sde: after a whole look {s} isn't at v{d}\n", .{ table.file(), version });
            return error.InvariantBroken;
        }
    }
}

pub fn run(seed: u64) Error!Counts {
    const static = struct {
        var workload: Workload = undefined;
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0x5de0_5de0_5de0_5de0);
    const w = &static.workload;
    w.* = .{ .random = prng.random() };
    current = w;
    w.store = .{ .model = &w.model, .random = w.random };
    w.stream = .{ .handoff = handoff };
    w.loader.init(&w.out, &w.store, &w.stream, w.now);
    var steps: u32 = 0;
    while (steps < steps_max) : (steps += 1) try step(w);
    try settle(w);
    fold(w);
    assert(w.counts.steps >= steps_max);
    return w.counts;
}
