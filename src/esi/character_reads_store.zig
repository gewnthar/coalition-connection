//! The character read jobs' store on Postgres (roadmap core 59): runs each job a read job
//! (src/esi/character_reads.zig) gives it as one statement on the driver.
//!
//! Job:
//!   One exchange per job slot, under `job_tag_base` plus the slot, so every running job
//!   may have a statement out at once. A plan runs `Plan` and decodes its row into the
//!   job's `Planned`; a token's refresh and a refused grant run tokens/store.zig's
//!   `Refreshed` and `Forget`; each part runs its store statement with its lists written as
//!   text. Every statement returns at most one row; the result is the row count. A job the
//!   driver can't take now is refused with `error.Busy`, and the job tries again later.
//!
//! Inputs:
//!   The jobs; the driver's frames; rows read back (untrusted, decoded with named errors).
//!
//! Outputs:
//!   Driver jobs; each job's result, through `onDone`.
//!
//! Limits (src/constants.zig):
//!   character_reads_running_max exchanges.

const std = @import("std");
const assert = std.debug.assert;
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const token_store = @import("../tokens/store.zig");
const store = @import("character_store.zig");
const reads = @import("character_reads.zig");
const inventory_store = @import("inventory_store.zig");
const structures_store = @import("structures_store.zig");
const walk = @import("inventory_walk.zig");
const planets_store = @import("planets_store.zig");
const planets_walk = @import("planets_walk.zig");
const contracts_store = @import("contracts_store.zig");
const contracts_walk = @import("contracts_walk.zig");
const projects_store = @import("projects_store.zig");
const projects_walk = @import("projects_walk.zig");
const industry_jobs_store = @import("industry_jobs_store.zig");
const attributes_store = @import("attributes_store.zig");
const dens_store = @import("dens_store.zig");
const dens_walk = @import("dens_walk.zig");
const fats = @import("../users/fats.zig");

const slots_max = reads.running_max;

/// The jobs' tags: this base plus the slot, below 16 bits, so never one of the login's,
/// and none of the other sweeps'.
pub const job_tag_base: u64 = 0xc400;

comptime {
    assert(job_tag_base + slots_max < 1 << 16);
    for (.{ @import("../tokens/sweep.zig").job_tag, @import("../mail/sender.zig").job_tag, @import("affiliation_store.zig").job_tag }) |tag| {
        assert(tag < job_tag_base or tag >= job_tag_base + slots_max);
    }
}

/// Whether `tag` is one of this store's.
pub fn isJobTag(tag: u64) bool {
    const result = tag >= job_tag_base and tag < job_tag_base + slots_max;
    assert(!result or tag < 1 << 16);
    return result;
}

pub const Error = query.Error || store.RowError || inventory_store.RowError || error{
    /// A statement returned more than one row.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

const Exchange = struct {
    job: ?reads.Job = null,
    query: query.Query = undefined,
    rows: u32 = 0,
    failure: ?Error = null,
    sqlstate: ?[5]u8 = null,
    lists: store.Lists = @splat(.{}),
    times: store.List = .{},
    texts: inventory_store.Texts = .{},
    colony_texts: planets_store.Texts = .{},
    contract_texts: contracts_store.Texts = .{},
    project_texts: projects_store.Texts = .{},
    job_texts: industry_jobs_store.Texts = .{},
    den_texts: dens_store.Texts = .{},
    fleet_text: [fats.members_text_size_max]u8 = undefined,
};

/// Generic over `Storage`: the driver, or a test's stand-in with its `stopping` and
/// `submit`.
pub fn Store(comptime Storage: type) type {
    return struct {
        const Self = @This();

        storage: *Storage,
        exchanges: [slots_max]Exchange,
        failed_total: u64,

        pub fn init(self: *Self, storage: *Storage) void {
            self.storage = storage;
            for (&self.exchanges) |*exchange| exchange.* = .{};
            self.failed_total = 0;
            assert(!storage.stopping);
            assert(self.exchanges[0].job == null);
        }

        /// Hands slot `slot`'s job to the driver, or refuses it while the driver can't take
        /// it.
        pub fn submit(self: *Self, slot: u8, job: reads.Job, now: u64) error{Busy}!void {
            assert(slot < slots_max);
            const exchange = &self.exchanges[slot];
            assert(exchange.job == null);
            if (self.storage.stopping) return error.Busy;
            // Field by field: the lists stay, and are reset as each statement writes them.
            exchange.job = job;
            exchange.rows = 0;
            exchange.failure = null;
            exchange.sqlstate = null;
            self.storage.submit(job_tag_base + slot, .{ .context = exchange, .start = start, .receive = receive }, now) catch {
                exchange.job = null;
                return error.Busy;
            };
            assert(exchange.job != null);
        }

        /// The driver ended a job under one of the store's tags: the slot, and its row
        /// count or why it failed.
        pub fn onDone(self: *Self, done: driver.Done) struct { slot: u8, result: reads.StoreError!u32 } {
            assert(isJobTag(done.tag));
            const slot: u8 = @intCast(done.tag - job_tag_base);
            const exchange = &self.exchanges[slot];
            assert(exchange.job != null);
            exchange.job = null;
            done.result catch |err| {
                self.failed_total += 1;
                if (err == error.ExchangeFailed) {
                    if (exchange.sqlstate) |state| {
                        std.log.warn("character reads store: refused, SQLSTATE {s}", .{&state});
                    } else std.log.warn("character reads store: {t}", .{exchange.failure.?});
                }
                return .{ .slot = slot, .result = error.StoreFailed };
            };
            assert(exchange.failure == null);
            return .{ .slot = slot, .result = exchange.rows };
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const exchange: *Exchange = @ptrCast(@alignCast(context));
            assert(exchange.rows == 0);
            exchange.query = startQuery(exchange, writer) catch |err| return fail(exchange, err);
            assert(writer.written().len > 0);
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
            const exchange: *Exchange = @ptrCast(@alignCast(context));
            assert(exchange.job != null);
            // Each job is one statement: nothing more is written after `start`.
            _ = writer;
            const step = exchange.query.receive(frame) catch |err| return fail(exchange, err);
            switch (step) {
                .pending => return .pending,
                .row => |row| {
                    var fields = row;
                    takeRow(exchange, &fields) catch |err| return fail(exchange, err);
                    return .pending;
                },
                .done => |outcome| {
                    if (outcome.sqlstate) |state| {
                        exchange.sqlstate = state;
                        return fail(exchange, error.QueryRefused);
                    }
                    return .{ .done = outcome.status };
                },
            }
        }
    };
}

fn startQuery(exchange: *Exchange, writer: *wire.Writer) Error!query.Query {
    const job = exchange.job.?;
    assert(exchange.failure == null);
    switch (job) {
        .plan => |plan| return query.startExtended(writer, store.Plan, &.{ .{ .int8 = plan.character_id }, .{ .int8 = @intCast(plan.user_id) } }),
        .refreshed => |r| return query.startExtended(writer, token_store.Refreshed, &token_store.refreshedParameters(r.character_id, r.sealed, r.stored_at_us)),
        .forget => |f| return query.startExtended(writer, token_store.Forget, &token_store.forgetParameters(f.character_id, f.stored_at_us)),
        .skills => |s| return query.startExtended(writer, store.StoreSkills, &store.skillsParameters(s.meta.character_id, s.meta.user_id, s.meta.etag, s.meta.expires, s.summary, s.list, &exchange.lists)),
        .queue => |q| return query.startExtended(writer, store.StoreQueue, &store.queueParameters(q.meta.character_id, q.meta.user_id, q.meta.etag, q.meta.expires, q.list, &exchange.lists, &exchange.times)),
        .location => |l| return query.startExtended(writer, store.StoreLocation, &store.locationParameters(l.meta.character_id, l.meta.user_id, l.meta.etag, l.meta.expires, l.location)),
        .ship => |s| return query.startExtended(writer, store.StoreShip, &store.shipParameters(s.meta.character_id, s.meta.user_id, s.meta.etag, s.meta.expires, s.ship)),
        .wallet => |w| return query.startExtended(writer, store.StoreWallet, &store.walletParameters(w.meta.character_id, w.meta.user_id, w.meta.etag, w.meta.expires, w.cents)),
        .attributes => |a| return query.startExtended(writer, attributes_store.StoreAttributes, &attributes_store.attributesParameters(a.meta.character_id, a.meta.user_id, a.meta.etag, a.meta.expires, a.read)),
        .online => |o| return query.startExtended(writer, store.StoreOnline, &store.onlineParameters(o.meta.character_id, o.meta.user_id, o.meta.expires, o.seen, o.session, o.due_s)),
        .jobs => |j| return query.startExtended(writer, industry_jobs_store.StoreJobs, &industry_jobs_store.jobsParameters(j.meta.character_id, j.meta.user_id, j.meta.etag, j.meta.expires, j.list, &exchange.job_texts)),
        .unchanged => |u| return query.startExtended(writer, store.Unchanged, &store.unchangedParameters(u.character_id, u.part, u.expires)),
        .refused => |r| return query.startExtended(writer, store.Refused, &store.refusedParameters(r.character_id, r.user_id, r.part)),
        .inventory => |step| return startInventory(exchange, step, writer),
        .planets => |step| return startPlanets(exchange, step, writer),
        .contracts => |step| return startContracts(exchange, step, writer),
        .projects => |step| return startProjects(exchange, step, writer),
        .dens => |step| return startDens(exchange, step, writer),
        .fleet => |f| return query.startExtended(writer, fats.Store, &(fats.storeParameters(f.character_id, f.fleet_id, f.outcome, f.members, f.wall, &exchange.fleet_text) catch return error.RowInvalid)),
    }
}

fn startDens(exchange: *Exchange, step: dens_walk.Job, writer: *wire.Writer) Error!query.Query {
    assert(exchange.job.? == .dens);
    assert(exchange.failure == null);
    switch (step) {
        .begin => |b| return query.startExtended(writer, dens_store.Begin, &dens_store.headParameters(b.who.character_id, b.who.user_id)),
        .list => |l| return query.startExtended(writer, dens_store.StoreList, &dens_store.listParameters(l.who.character_id, l.who.user_id, l.rows, &exchange.den_texts)),
        .due_dens => |d| return query.startExtended(writer, dens_store.DueDens, &dens_store.headParameters(d.who.character_id, d.who.user_id)),
        .den => |d| return query.startExtended(writer, dens_store.StoreDen, &dens_store.denParameters(d.who.character_id, d.who.user_id, d.den_id, d.den)),
        .operations => |o| return query.startExtended(writer, dens_store.StoreOperations, &dens_store.operationsParameters(o.who.character_id, o.who.user_id, o.rows, &exchange.den_texts)),
        .due_operations => |d| return query.startExtended(writer, dens_store.DueOperations, &dens_store.headParameters(d.who.character_id, d.who.user_id)),
        .operation => |o| return query.startExtended(writer, dens_store.StoreOperation, &dens_store.operationParameters(o.who.character_id, o.who.user_id, o.id, o.operation)),
        .switch_read => |w| return query.startExtended(writer, dens_store.Switch, &dens_store.switchParameters(w.who.character_id, w.who.user_id, w.expires)),
        .stop => |w| return query.startExtended(writer, dens_store.Stop, &dens_store.stopParameters(w.who.character_id, w.who.user_id, w.expires, w.failure)),
        .refused => |r| return query.startExtended(writer, store.Refused, &store.refusedParameters(r.who.character_id, r.who.user_id, .dens)),
    }
}

/// One row of a dens read's statement: `Begin`'s and the due lists' are decoded into the
/// walk; every other returns the character's ID, which is all a row says.
fn takeDensRow(exchange: *Exchange, step: dens_walk.Job, row: *query.Row) Error!void {
    assert(exchange.job.? == .dens);
    assert(exchange.failure == null);
    switch (step) {
        .begin => |b| {
            if (row.columns != 2) return error.RowInvalid;
            const character = try row.field();
            b.out.* = try dens_store.decodeBegin(character, try row.field());
        },
        .due_dens => |d| {
            if (row.columns != 2) return error.RowInvalid;
            const character = try row.field();
            try dens_store.decodeDueDens(character, try row.field(), d.out);
        },
        .due_operations => |d| {
            if (row.columns != 2) return error.RowInvalid;
            const character = try row.field();
            try dens_store.decodeDueOperations(character, try row.field(), d.out);
        },
        else => if (row.columns != 1) return error.RowInvalid,
    }
}

fn startProjects(exchange: *Exchange, step: projects_walk.Job, writer: *wire.Writer) Error!query.Query {
    assert(exchange.job.? == .projects);
    assert(exchange.rows == 0);
    switch (step) {
        .begin => |b| return query.startExtended(writer, projects_store.Begin, &projects_store.beginParameters(b.character_id, b.user_id)),
        .page => |p| return query.startExtended(writer, projects_store.StorePage, &projects_store.pageParameters(p.head, p.rows, p.after, &exchange.project_texts)),
        .restart => |r| return query.startExtended(writer, projects_store.Restart, &projects_store.restartParameters(r.head)),
        .due => |d| {
            d.out.count = 0;
            return query.startExtended(writer, projects_store.DueDetails, &projects_store.dueParameters(d.head));
        },
        .detail => |d| return query.startExtended(writer, projects_store.StoreDetail, &projects_store.detailParameters(d.head, d.number, d.project)),
        .switch_read => |w| return query.startExtended(writer, projects_store.Switch, &projects_store.switchParameters(w.head, w.expires)),
        .stop => |w| return query.startExtended(writer, projects_store.Stop, &projects_store.stopParameters(w.head, w.failure, w.expires)),
        .refused => |r| return query.startExtended(writer, store.Refused, &store.refusedParameters(r.character_id, r.user_id, .corp_projects)),
    }
}

/// One row of a projects read's statement: `Begin`'s and `DueDetails`' are decoded into
/// the walk; every other returns the character's ID, which is all a row says.
fn takeProjectsRow(exchange: *Exchange, step: projects_walk.Job, row: *query.Row) Error!void {
    assert(exchange.job.? == .projects);
    assert(exchange.failure == null);
    switch (step) {
        .begin => |b| {
            if (row.columns != 3) return error.RowInvalid;
            var fields: [3]?[]const u8 = undefined;
            for (&fields) |*field| field.* = try row.field();
            try projects_store.decodeBegin(&fields, b.out);
        },
        .due => |d| {
            if (row.columns != 2) return error.RowInvalid;
            const number = try row.field();
            const due = try projects_store.decodeDue(number, try row.field()) orelse return;
            if (d.out.count >= projects_walk.details_max) return error.RowInvalid;
            d.out.rows[d.out.count] = due;
            d.out.count += 1;
        },
        else => if (row.columns != 1) return error.RowInvalid,
    }
}

fn startContracts(exchange: *Exchange, step: contracts_walk.Job, writer: *wire.Writer) Error!query.Query {
    assert(exchange.job.? == .contracts);
    assert(exchange.rows == 0);
    switch (step) {
        .begin => |b| return query.startExtended(writer, contracts_store.Begin, &contracts_store.beginParameters(b.character_id, b.user_id, b.corporation)),
        .batch => |b| return query.startExtended(writer, contracts_store.StoreBatch, &contracts_store.batchParameters(b.head, b.rows, &exchange.contract_texts)),
        .switch_read => |w| return query.startExtended(writer, contracts_store.Switch, &contracts_store.switchParameters(w.head, w.expires)),
        .stop => |w| return query.startExtended(writer, contracts_store.Stop, &contracts_store.stopParameters(w.head, w.failure, w.expires)),
        .refused => |r| return query.startExtended(writer, store.Refused, &store.refusedParameters(r.character_id, r.user_id, if (r.corporation) .corp_contracts else .contracts)),
    }
}

fn startPlanets(exchange: *Exchange, step: planets_walk.Job, writer: *wire.Writer) Error!query.Query {
    assert(exchange.job.? == .planets);
    assert(exchange.rows == 0);
    switch (step) {
        .begin => |b| return query.startExtended(writer, planets_store.Begin, &planets_store.beginParameters(b.character_id, b.user_id)),
        .colony => |c| return query.startExtended(writer, planets_store.StoreColony, &planets_store.colonyParameters(c.character_id, c.user_id, c.read, c.colony, c.layout, &exchange.colony_texts)),
        .switch_read => |w| return query.startExtended(writer, planets_store.Switch, &planets_store.switchParameters(w.character_id, w.user_id, w.read, w.expires)),
        .stop => |w| return query.startExtended(writer, planets_store.Stop, &planets_store.stopParameters(w.character_id, w.user_id, w.read, w.failure, w.expires)),
        .refused => |r| return query.startExtended(writer, store.Refused, &store.refusedParameters(r.character_id, r.user_id, .planets)),
    }
}

fn startInventory(exchange: *Exchange, step: walk.Job, writer: *wire.Writer) Error!query.Query {
    assert(exchange.job.? == .inventory);
    assert(exchange.rows == 0);
    const texts = &exchange.texts;
    switch (step) {
        .begin => |b| return query.startExtended(writer, inventory_store.Begin, &inventory_store.beginParameters(b.character_id, b.user_id)),
        .items => |i| return query.startExtended(writer, inventory_store.StoreItems, &inventory_store.itemsParameters(i.character_id, i.user_id, i.read, i.rows, texts)),
        .blueprints => |b| return query.startExtended(writer, inventory_store.StoreBlueprints, &inventory_store.blueprintsParameters(b.character_id, b.user_id, b.read, b.rows, texts)),
        .wanted => |w| return query.startExtended(writer, inventory_store.NamesWanted, &inventory_store.wantedParameters(w.character_id, w.read, w.after)),
        .names => |n| return query.startExtended(writer, inventory_store.StoreNames, &inventory_store.namesParameters(n.character_id, n.user_id, n.read, n.rows, texts)),
        .switch_read => |w| return query.startExtended(writer, inventory_store.Switch, &inventory_store.switchParameters(w.character_id, w.user_id, w.read, w.expires)),
        .stop => |w| return query.startExtended(writer, inventory_store.Stop, &inventory_store.stopParameters(w.character_id, w.user_id, w.read, w.failure, w.expires)),
        .refused => |r| return query.startExtended(writer, store.Refused, &store.refusedParameters(r.character_id, r.user_id, .inventory)),
        .structures => |w| return query.startExtended(writer, structures_store.Wanted, &structures_store.wantedParameters(w.character_id, w.read)),
        .structure => |k| return query.startExtended(writer, structures_store.Keep, &structures_store.keepParameters(k.character_id, k.user_id, k.structure_id, k.name, k.system_id)),
    }
}

fn takeRow(exchange: *Exchange, row: *query.Row) Error!void {
    assert(exchange.job != null);
    const rows_max: u32 = switch (exchange.job.?) {
        .inventory => |step| switch (step) {
            .wanted => inventory_store.wanted_max,
            .structures => structures_store.per_read_max,
            else => 1,
        },
        // The details due, then the row that says the list was found.
        .projects => |step| switch (step) {
            .due => projects_walk.details_max + 1,
            else => 1,
        },
        else => 1,
    };
    if (exchange.rows == rows_max) return error.RowsTooMany;
    switch (exchange.job.?) {
        .plan => |plan| {
            assert(row.columns == store.Plan.column_types.len);
            var fields: [store.Plan.column_types.len]?[]const u8 = undefined;
            for (&fields) |*field| field.* = try row.field();
            try store.decodePlan(&fields, plan.out);
        },
        .inventory => |step| {
            assert(row.columns == 1);
            switch (step) {
                .begin => |b| b.out.* = try inventory_store.decodePositive(try row.field()),
                .wanted => |w| w.out[exchange.rows] = try inventory_store.decodePositive(try row.field()),
                .structures => |w| w.out[exchange.rows] = try structures_store.decodeId(try row.field()),
                // Every other step returns the character's ID, which is all a row says.
                else => {},
            }
        },
        .contracts => |step| switch (step) {
            .begin => |b| {
                if (row.columns != 2) return error.RowInvalid;
                const read = try row.field();
                const begun = try contracts_store.decodeBegin(read, try row.field());
                b.out.* = .{ .read = begun.read, .owner_id = begun.owner_id };
            },
            // Every other step returns the character's ID, which is all a row says.
            else => if (row.columns != 1) return error.RowInvalid,
        },
        .projects => |step| try takeProjectsRow(exchange, step, row),
        .dens => |step| try takeDensRow(exchange, step, row),
        .planets => |step| {
            assert(row.columns == 1);
            switch (step) {
                .begin => |b| b.out.* = try inventory_store.decodePositive(try row.field()),
                // Every other step returns the character's ID, which is all a row says.
                else => {},
            }
        },
        // Every other statement returns the character's ID, which is all a row says.
        else => assert(row.columns == 1),
    }
    assert(exchange.failure == null);
    exchange.rows += 1;
}

fn fail(exchange: *Exchange, err: Error) error{ExchangeFailed} {
    assert(exchange.failure == null);
    assert(exchange.job != null);
    exchange.failure = err;
    return error.ExchangeFailed;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const Backend = @import("../tokens/test_backend.zig").Backend;
const seal = @import("../tokens/seal.zig");
const parts = @import("character_parts.zig");
const scopes = @import("../sso/scopes.zig");

const TestStorage = struct {
    stopping: bool = false,
    full: bool = false,
    tag: u64 = 0,
    exchange: ?driver.Exchange = null,

    pub fn submit(self: *TestStorage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(isJobTag(tag) and now > 0);
        if (self.full) return error.QueueFull;
        self.tag = tag;
        self.exchange = exchange;
    }
};

const Run = struct {
    storage: TestStorage = .{},
    store: Store(TestStorage) = undefined,
    buffer: [64 * 1024]u8 = undefined,
    writer: wire.Writer = undefined,

    fn begin(run: *Run, slot: u8, job: reads.Job) !void {
        try run.store.submit(slot, job, 1);
        const exchange = run.storage.exchange.?;
        run.writer = .init(&run.buffer);
        try exchange.start(exchange.context, &run.writer);
    }

    fn feed(run: *Run, backend: *const Backend) error{ExchangeFailed}!driver.Exchange.Step {
        const exchange = run.storage.exchange.?;
        return backend.feed(exchange.context, exchange.receive, &run.writer);
    }

    fn done(run: *Run, result: driver.JobError!void) reads.StoreError!u32 {
        run.storage.exchange = null;
        const ended = run.store.onDone(.{ .tag = run.storage.tag, .result = result });
        assert(ended.slot == run.storage.tag - job_tag_base);
        return ended.result;
    }

    fn written(run: *const Run, text: []const u8) bool {
        return std.mem.find(u8, run.writer.written(), text) != null;
    }
};

/// A RowDescription of binary columns of `types`.
fn describe(backend: *Backend, types: []const query.Type) void {
    var body: [2 + @as(u32, query.columns_max) * 20]u8 = undefined;
    assert(types.len <= query.columns_max);
    std.mem.writeInt(i16, body[0..2], @intCast(types.len), .big);
    var at: u32 = 2;
    for (types) |kind| {
        const column = "c\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00";
        @memcpy(body[at..][0..column.len], column);
        at += column.len;
        std.mem.writeInt(i32, body[at..][0..4], @backingInt(kind), .big);
        @memcpy(body[at + 4 ..][0..8], "\xff\xff" ++ "\xff\xff\xff\xff" ++ "\x00\x01");
        at += 12;
    }
    backend.message('1', "");
    backend.message('2', "");
    backend.message('T', body[0..at]);
}

fn dataRow(backend: *Backend, fields: []const ?[]const u8) void {
    var body: [2048]u8 = undefined;
    std.mem.writeInt(i16, body[0..2], @intCast(fields.len), .big);
    var at: u32 = 2;
    for (fields) |field| {
        if (field) |bytes| {
            std.mem.writeInt(i32, body[at..][0..4], @intCast(bytes.len), .big);
            @memcpy(body[at + 4 ..][0..bytes.len], bytes);
            at += @intCast(4 + bytes.len);
        } else {
            std.mem.writeInt(i32, body[at..][0..4], -1, .big);
            at += 4;
        }
    }
    backend.message('D', body[0..at]);
}

test "character reads store: a plan decodes its row into the job's plan" {
    const static = struct {
        var run: Run = .{};
        var planned: store.Planned = .{};
    };
    const run = &static.run;
    run.store.init(&run.storage);
    try run.begin(3, .{ .plan = .{ .character_id = 90000001, .user_id = 4, .out = &static.planned } });
    try testing.expect(run.written("LEFT JOIN esi_reads r0"));
    try testing.expectEqual(job_tag_base + 3, run.storage.tag);
    var backend: Backend = .{};
    describe(&backend, store.Plan.column_types);
    var fields: [store.Plan.column_types.len]?[]const u8 = @splat(null);
    var numbers: [3][8]u8 = undefined;
    std.mem.writeInt(i64, &numbers[0], 77, .big);
    std.mem.writeInt(i64, &numbers[1], @intCast(scopes.known), .big);
    fields[0] = "\x00\x01";
    fields[1] = "\x00\x02";
    fields[2] = &@as([seal.nonce_length]u8, @splat(1));
    fields[3] = &@as([seal.tag_length]u8, @splat(2));
    fields[4] = "ct";
    fields[5] = &numbers[0];
    fields[6] = &numbers[1];
    std.mem.writeInt(i64, &numbers[2], 0, .big);
    fields[7] = &numbers[2];
    for (0..parts.all.len) |index| fields[10 + 4 * index] = "\x00";
    dataRow(&backend, &fields);
    backend.end("SELECT 1\x00");
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&backend));
    try testing.expectEqual(@as(u32, 1), try run.done({}));
    try testing.expectEqual(@as(i64, 77), static.planned.stored_at_us);
    try testing.expectEqual(@as(u64, 0), static.planned.ticked);
    try testing.expectEqualStrings("ct", static.planned.stored().ciphertext);
}

test "character reads store: each part's statement goes with its lists, and a second row fails" {
    const static = struct {
        var run: Run = .{};
        var ship: parts.Ship = undefined;
        var sealed: seal.Sealed = std.mem.zeroes(seal.Sealed);
    };
    const run = &static.run;
    run.store.init(&run.storage);
    static.ship.type_id = 670;
    static.ship.name_len = 4;
    @memcpy(static.ship.name[0..4], "Moa!");
    static.sealed.version = seal.version;
    static.sealed.len = 3;
    const meta: reads.Meta = .{ .character_id = 9, .user_id = 4, .etag = "\"e\"", .expires = 100 };
    const skills = [_]parts.Skill{ .{ .skill_id = 3300, .trained_level = 5, .active_level = 4, .points = 256000 }, .{ .skill_id = 3301, .trained_level = 1, .active_level = 1, .points = 250 } };
    const entries = [_]parts.QueueEntry{.{ .position = 0, .skill_id = 3300, .level = 5, .start = null, .finish = 99 }};
    const jobs = [_]struct { job: reads.Job, text: []const u8 }{
        .{ .job = .{ .skills = .{ .meta = meta, .summary = .{ .total_sp = 1, .unallocated_sp = 0, .count = 2 }, .list = &skills } }, .text = "256000,250" },
        .{ .job = .{ .queue = .{ .meta = meta, .list = &entries } }, .text = "INSERT INTO character_queue" },
        .{ .job = .{ .location = .{ .meta = meta, .location = .{ .system_id = 30000142 } } }, .text = "structure_id = EXCLUDED.structure_id" },
        .{ .job = .{ .ship = .{ .meta = meta, .ship = &static.ship } }, .text = "Moa!" },
        .{ .job = .{ .wallet = .{ .meta = meta, .cents = -5 } }, .text = "wallet_cents" },
        .{ .job = .{ .unchanged = .{ .character_id = 9, .part = .ship, .expires = 5 } }, .text = "refused_at IS NULL" },
        .{ .job = .{ .refused = .{ .character_id = 9, .user_id = 4, .part = .ship } }, .text = "refused_at = now()" },
        .{ .job = .{ .refreshed = .{ .character_id = 9, .sealed = &static.sealed, .stored_at_us = 8 } }, .text = "UPDATE esi_tokens" },
        .{ .job = .{ .forget = .{ .character_id = 9, .stored_at_us = 8 } }, .text = "DELETE FROM esi_tokens" },
    };
    for (jobs) |case| {
        try run.begin(0, case.job);
        try testing.expect(run.written(case.text));
        var backend: Backend = .{};
        backend.head(&.{@backingInt(query.Type.int8)});
        backend.idRow(9);
        backend.end("INSERT 0 1\x00");
        try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&backend));
        try testing.expectEqual(@as(u32, 1), try run.done({}));
    }
    try run.begin(1, jobs[4].job);
    var backend: Backend = .{};
    backend.head(&.{@backingInt(query.Type.int8)});
    backend.idRow(9);
    backend.idRow(9);
    try testing.expectError(error.ExchangeFailed, run.feed(&backend));
    try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
    try testing.expectEqual(@as(u64, 1), run.store.failed_total);
}

test "character reads store: busy while stopping or with the line full" {
    const static = struct {
        var run: Run = .{};
    };
    const run = &static.run;
    run.store.init(&run.storage);
    run.storage.full = true;
    const job: reads.Job = .{ .wallet = .{ .meta = .{ .character_id = 1, .user_id = 1, .etag = null, .expires = 1 }, .cents = 0 } };
    try testing.expectError(error.Busy, run.store.submit(2, job, 1));
    try testing.expect(run.store.exchanges[2].job == null);
    run.storage.full = false;
    run.storage.stopping = true;
    try testing.expectError(error.Busy, run.store.submit(2, job, 1));
}

/// Feeds a head and `count` rows of item IDs from 100 on, in backends of 300 rows.
fn feedRows(run: *Run, first: u32, count: u32) error{ExchangeFailed}!driver.Exchange.Step {
    var step: driver.Exchange.Step = .pending;
    var at: u32 = first;
    while (at < count) {
        var backend: Backend = .{};
        if (at == 0) backend.head(&.{@backingInt(query.Type.int8)});
        const end = @min(count, at + 300);
        while (at < end) : (at += 1) backend.idRow(100 + at);
        step = try run.feed(&backend);
    }
    return step;
}

test "character reads store: inventory steps go with their lists, a read number and a batch of items read back" {
    const static = struct {
        var run: Run = .{};
        var read: u64 = 0;
        var wanted: [inventory_store.wanted_max]u64 = undefined;
    };
    const run = &static.run;
    run.store.init(&run.storage);
    var item: @import("inventory.zig").Item = .{ .item_id = 5, .location_id = 60003760, .type_id = 587, .quantity = 3, .singleton = true, .flag = .{} };
    @memcpy(item.flag.bytes[0..6], "Hangar");
    item.flag.len = 6;
    const steps = [_]struct { job: walk.Job, text: []const u8 }{
        .{ .job = .{ .items = .{ .character_id = 9, .user_id = 4, .read = 2, .rows = &.{item} } }, .text = "Hangar" },
        .{ .job = .{ .switch_read = .{ .character_id = 9, .user_id = 4, .read = 2, .expires = 100 } }, .text = "SET shown = $3" },
        .{ .job = .{ .stop = .{ .character_id = 9, .user_id = 4, .read = 2, .failure = .changed, .expires = 100 } }, .text = "SET failure = $3" },
        .{ .job = .{ .refused = .{ .character_id = 9, .user_id = 4 } }, .text = "refused_at = now()" },
    };
    for (steps) |case| {
        try run.begin(0, .{ .inventory = case.job });
        try testing.expect(run.written(case.text));
        var backend: Backend = .{};
        backend.head(&.{@backingInt(query.Type.int8)});
        backend.idRow(9);
        backend.end("INSERT 0 1\x00");
        try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&backend));
        try testing.expectEqual(@as(u32, 1), try run.done({}));
    }
    try run.begin(1, .{ .inventory = .{ .begin = .{ .character_id = 9, .user_id = 4, .out = &static.read } } });
    var backend: Backend = .{};
    backend.head(&.{@backingInt(query.Type.int8)});
    backend.idRow(12);
    backend.end("SELECT 1\x00");
    _ = try run.feed(&backend);
    try testing.expectEqual(@as(u32, 1), try run.done({}));
    try testing.expectEqual(@as(u64, 12), static.read);
    // A batch of wanted items: every row is read back, one past the batch fails.
    const wanted_job: reads.Job = .{ .inventory = .{ .wanted = .{ .character_id = 9, .read = 2, .after = 0, .out = &static.wanted } } };
    try run.begin(1, wanted_job);
    try testing.expectEqual(driver.Exchange.Step.pending, try feedRows(run, 0, inventory_store.wanted_max));
    backend = .{};
    backend.end("SELECT 500\x00");
    _ = try run.feed(&backend);
    try testing.expectEqual(inventory_store.wanted_max, try run.done({}));
    try testing.expectEqual(@as(u64, 100 + inventory_store.wanted_max - 1), static.wanted[inventory_store.wanted_max - 1]);
    try run.begin(1, wanted_job);
    try testing.expectError(error.ExchangeFailed, feedRows(run, 0, inventory_store.wanted_max + 1));
    try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
    // A begin whose read number isn't positive fails.
    try run.begin(1, .{ .inventory = .{ .begin = .{ .character_id = 9, .user_id = 4, .out = &static.read } } });
    backend = .{};
    backend.head(&.{@backingInt(query.Type.int8)});
    backend.idRow(0);
    try testing.expectError(error.ExchangeFailed, run.feed(&backend));
    try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
}

/// A `DueDetails` row: a project's number and ID, or the closing row (number 0, NULL).
fn dueRow(backend: *Backend, number: i64, id: ?[]const u8) void {
    assert(number >= 0);
    assert((number == 0) == (id == null));
    var body: [2 + 4 + 8 + 4 + 64]u8 = undefined;
    std.mem.writeInt(i16, body[0..2], 2, .big);
    std.mem.writeInt(i32, body[2..6], 8, .big);
    std.mem.writeInt(i64, body[6..14], number, .big);
    std.mem.writeInt(i32, body[14..18], if (id) |text| @intCast(text.len) else -1, .big);
    const len: usize = if (id) |text| text.len else 0;
    if (id) |text| @memcpy(body[18..][0..len], text);
    backend.message('D', body[0 .. 18 + len]);
}

test "character reads store: a projects read's details due come back each, with the closing row" {
    const static = struct {
        var run: Run = .{};
        var due: projects_walk.DueList = .{};
    };
    const run = &static.run;
    run.store.init(&run.storage);
    const head: projects_store.Head = .{ .character_id = 9, .user_id = 4, .corporation_id = 98_000_001, .read = 2 };
    const id = "00000000-0000-0000-0000-00000000000a";
    try run.begin(0, .{ .projects = .{ .due = .{ .head = head, .out = &static.due } } });
    try testing.expect(run.written("LIMIT 20"));
    var backend: Backend = .{};
    backend.head(&.{ @backingInt(query.Type.int8), @backingInt(query.Type.text) });
    var at: i64 = 1;
    while (at <= projects_walk.details_max) : (at += 1) dueRow(&backend, at, id);
    dueRow(&backend, 0, null);
    backend.end("SELECT 21\x00");
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&backend));
    try testing.expectEqual(@as(u32, projects_walk.details_max + 1), try run.done({}));
    try testing.expectEqual(@as(u8, projects_walk.details_max), static.due.count);
    try testing.expectEqualStrings(id, &static.due.rows[0].id);
}
