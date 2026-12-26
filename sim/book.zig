//! Workload for the industry book (src/industry/shelf.zig, fill.zig): the real shelf and
//! fill job against a scripted Postgres, with Build pages reading while it fills.
//!
//! The model's data has a release; each release's recipes and items follow from its
//! number alone, so which release a recipe came from is always known. Each step a release
//! may arrive. A fill in flight hears a few backend messages a step, so it spans several
//! steps while pages read; it may also be refused, lose its connection, or meet a row it
//! must refuse. Each step a page may open: it copies the recipe of a thing out of the
//! current book, as the Build page does, and holds the copy for a while.
//!
//! Invariants, after every step: the current book holds exactly one release, whole; it
//! never changes while a fill is in flight; and each copy a page holds is still the recipe
//! of the release it came from. With faults off, the next look leaves the book at the
//! latest release. Every loop is bounded; a seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const driver = cc.pg.driver;
const wire = cc.pg.wire;
const query = cc.pg.query;
const book_type = cc.industry.book;
const fill = cc.industry.fill;
const shelf_type = cc.industry.shelf;
const plan_type = cc.live.build_plan;
const page = cc.live.build_page;
const address = cc.live.build_address;
const mine = cc.industry.mine;

pub const Error = error{ InvariantBroken, OutOfBounds };

pub const Counts = struct {
    steps: u64 = 0,
    releases: u64 = 0,
    fills: u64 = 0,
    unchanged: u64 = 0,
    failures: u64 = 0,
    dropped: u64 = 0,
    bad_rows: u64 = 0,
    pages: u64 = 0,
    pages_while_filling: u64 = 0,
    swaps_while_held: u64 = 0,
    queue_full: u64 = 0,
    checks: u64 = 0,
    trace: u64 = 0xcbf29ce484222325,
};

const steps_max: u32 = 3_000;
/// Pages that hold a copy at once.
const held_max: u32 = 8;
/// Backend messages a fill hears in a step.
const messages_per_step_max: u32 = 6;
const message_size_max: u32 = 512;
const messages_max: u32 = 256;
const material_ids = [_]u32{ 34, 35, 36, 37 };

fn mix(trace: *u64, value: u64) void {
    trace.* = (trace.* ^ value) *% 0x100000001b3;
}

/// Things release `release` makes: products 1000 to 1000 + count - 1.
fn thingCount(release: u32) u32 {
    return 10 + release % 7;
}

/// What one run of thing `at` takes of material `index` in release `release`: the release
/// can be read back from it.
fn quantityOf(release: u32, at: u32, index: u32) u32 {
    assert(at < 64 and index < material_ids.len);
    return (release + 1) * 10_000 + at * 10 + index + 1;
}

fn releaseOf(quantity: u32) u32 {
    assert(quantity >= 10_000);
    return quantity / 10_000 - 1;
}

/// The scripted backend: the messages of one statement at a time, handed to the job a few
/// a step.
const Backend = struct {
    messages: [messages_max][message_size_max]u8 = undefined,
    lens: [messages_max]u16 = undefined,
    count: u32 = 0,
    next: u32 = 0,

    fn add(b: *Backend, kind: u8, body: []const u8) void {
        assert(b.count < messages_max and body.len + 5 <= message_size_max);
        b.messages[b.count][0] = kind;
        std.mem.writeInt(i32, b.messages[b.count][1..5], @intCast(body.len + 4), .big);
        @memcpy(b.messages[b.count][5..][0..body.len], body);
        b.lens[b.count] = @intCast(body.len + 5);
        b.count += 1;
    }

    fn head(b: *Backend, columns: []const query.Type) void {
        assert(columns.len <= 8);
        var body: [2 + 8 * 20]u8 = undefined;
        std.mem.writeInt(i16, body[0..2], @intCast(columns.len), .big);
        var at: u32 = 2;
        for (columns) |column| {
            @memcpy(body[at..][0..8], "c\x00\x00\x00\x00\x00\x00\x00");
            std.mem.writeInt(i32, body[at + 8 ..][0..4], @backingInt(column), .big);
            @memcpy(body[at + 12 ..][0..8], "\xff\xff\xff\xff\xff\xff\x00\x01");
            at += 20;
        }
        b.add('1', "");
        b.add('2', "");
        b.add('T', body[0..at]);
    }

    fn row(b: *Backend, fields: []const ?[]const u8) void {
        assert(fields.len <= 8);
        var body: [message_size_max]u8 = undefined;
        std.mem.writeInt(i16, body[0..2], @intCast(fields.len), .big);
        var at: u32 = 2;
        for (fields) |field| {
            const bytes = field orelse {
                std.mem.writeInt(i32, body[at..][0..4], -1, .big);
                at += 4;
                continue;
            };
            std.mem.writeInt(i32, body[at..][0..4], @intCast(bytes.len), .big);
            @memcpy(body[at + 4 ..][0..bytes.len], bytes);
            at += 4 + @as(u32, @intCast(bytes.len));
        }
        b.add('D', body[0..at]);
    }

    fn end(b: *Backend) void {
        assert(b.count + 2 <= messages_max);
        b.add('C', "SELECT 1\x00");
        b.add('Z', "I");
    }
};

const Storage = struct {
    stopping: bool = false,
    /// The driver's line is full for the next submit.
    full: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(s: *Storage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == shelf_type.job_tag);
        assert(now > 0);
        assert(s.exchange == null);
        if (s.full) {
            s.full = false;
            return error.QueueFull;
        }
        s.exchange = exchange;
    }
};

const Held = struct { release: u32, snapshot: plan_type.Snapshot };

const Workload = struct {
    random: std.Random,
    faults: bool = true,
    now: u64 = 1,
    release: u32 = 0,
    storage: Storage = .{},
    shelf: shelf_type.Shelf(Storage) = undefined,
    books: [2]book_type.Book = undefined,
    planner: cc.industry.planner.Planner = undefined,
    backend: Backend = .{},
    /// The statement the backend holds: 0 stamp, 1 recipes, 2 items, 3 none.
    statement: u8 = 3,
    /// The release the fill in flight was given.
    serving: u32 = 0,
    writer_buffer: [64 * 1024]u8 = undefined,
    writer: wire.Writer = undefined,
    held: [held_max]?Held = @splat(null),
    mine_ask: mine.Ask = .{},
    job: mine.Job = undefined,
    page_buffer: [64 * 1024]u8 = undefined,
    counts: Counts = .{},
};

fn int8(value: i64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .big);
    return bytes;
}

fn int2(value: i16) [2]u8 {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &bytes, value, .big);
    return bytes;
}

/// Loads the backend with the statement the job asks for next, from release `serving`.
fn script(w: *Workload) void {
    assert(w.statement < 3);
    assert(w.backend.next == w.backend.count);
    w.backend = .{};
    const release = w.serving;
    switch (w.statement) {
        0 => {
            var text: [32]u8 = undefined;
            w.backend.head(fill.Stamp.column_types);
            w.backend.row(&.{ std.fmt.bufPrint(&text, "blueprints={d}", .{release}) catch unreachable, &int8(release) });
        },
        1 => {
            w.backend.head(fill.Recipes.column_types);
            const bad = w.faults and w.random.uintLessThan(u8, 40) == 0;
            for (0..thingCount(release)) |at| {
                var inputs: [96]u8 = undefined;
                var iw: std.Io.Writer = .fixed(&inputs);
                for (material_ids, 0..) |id, index| {
                    iw.print("{s}{d}:{d}", .{ if (index == 0) "" else ",", id, quantityOf(release, @intCast(at), @intCast(index)) }) catch unreachable;
                }
                const product: i64 = if (bad and at == 3) 0 else 1000 + @as(i64, @intCast(at));
                w.backend.row(&.{ &int8(product), &int8(5000 + @as(i64, @intCast(at))), &int2(0), &int8(1), &int8(60), iw.buffered(), "3380:1" });
            }
            if (bad) w.counts.bad_rows += 1;
        },
        else => {
            w.backend.head(fill.Items.column_types);
            for (material_ids) |id| w.backend.row(&.{ &int8(id), "Mineral", &int8(18), "Mineral", &int8(10_000), &int8(500), &int8(450) });
        },
    }
    w.backend.end();
}

/// Hands the fill a few messages; ends it when it ends.
fn serve(w: *Workload) Error!void {
    const exchange = w.storage.exchange orelse return;
    var sent: u32 = 0;
    const limit = w.random.intRangeAtMost(u32, 1, messages_per_step_max);
    while (sent < limit) : (sent += 1) {
        if (w.backend.next == w.backend.count) script(w);
        const at = w.backend.next;
        const frame = wire.decodeFrame(w.backend.messages[at][0..w.backend.lens[at]]) catch return error.OutOfBounds;
        w.backend.next += 1;
        const result = exchange.receive(exchange.context, frame, &w.writer) catch {
            // A row the job refused: the driver ends the job with the failure.
            return finish(w, error.ExchangeFailed);
        };
        switch (result) {
            .pending => if (w.backend.messages[at][0] == 'Z') {
                w.statement += 1;
                w.backend.next = w.backend.count;
            },
            .done => return finish(w, {}),
        }
    }
}

fn finish(w: *Workload, result: driver.JobError!void) void {
    assert(w.storage.exchange != null);
    assert(w.shelf.filling);
    w.storage.exchange = null;
    w.statement = 3;
    w.backend = .{};
    const fills = w.shelf.counts.fills;
    w.shelf.onDone(.{ .tag = shelf_type.job_tag, .result = result }, w.now);
    if (w.shelf.counts.fills > fills) {
        for (w.held) |held| {
            if (held != null) w.counts.swaps_while_held += 1;
        }
    }
}

/// Starts the job the shelf submitted, as the driver does.
fn begin(w: *Workload) Error!void {
    const exchange = w.storage.exchange orelse return;
    if (w.statement != 3) return;
    w.writer = .init(&w.writer_buffer);
    exchange.start(exchange.context, &w.writer) catch return error.OutOfBounds;
    w.statement = 0;
    w.serving = w.release;
    w.backend = .{};
}

/// The release a book holds, whole, or null when it holds none or a mix.
fn releaseOfBook(book: *const book_type.Book) ?u32 {
    assert(book.recipe_count <= book_type.recipes_max);
    if (book.recipe_count == 0) return null;
    const first = releaseOf(book.inputsOf(&book.recipes[0])[0].quantity);
    if (book.recipe_count != thingCount(first)) return null;
    for (book.recipes[0..book.recipe_count], 0..) |*recipe, at| {
        const inputs = book.inputsOf(recipe);
        if (recipe.product != 1000 + at or inputs.len != material_ids.len) return null;
        for (inputs, 0..) |input, index| {
            if (input.quantity != quantityOf(first, @intCast(at), @intCast(index))) return null;
        }
    }
    return first;
}

/// A page opens: it copies a recipe out of the current book and holds it.
fn openPage(w: *Workload) void {
    const book = w.shelf.book() orelse return;
    const slot = w.random.uintLessThan(u32, held_max);
    const release = releaseOfBook(book) orelse return;
    const product = 1000 + w.random.uintLessThan(u32, book.recipe_count);
    var held: Held = .{ .release = release, .snapshot = undefined };
    held.snapshot.take(book, book.recipeOf(product).?);
    w.held[slot] = held;
    w.counts.pages += 1;
    if (w.shelf.filling) w.counts.pages_while_filling += 1;
}

fn check(w: *Workload, before: ?*const book_type.Book, stamp_before: u64) Error!void {
    w.counts.checks += 1;
    if (w.shelf.book()) |book| {
        if (releaseOfBook(book) == null) {
            std.debug.print("sim book: the current book holds no one release whole\n", .{});
            return error.InvariantBroken;
        }
        if (w.shelf.filling and before != null and (before.? != book or book.stamp != stamp_before)) {
            std.debug.print("sim book: the current book changed while a fill was in flight\n", .{});
            return error.InvariantBroken;
        }
    }
    for (&w.held) |*held| {
        if (held.* != null) try writePage(w, &held.*.?);
    }
}

/// Writes a held page as the Build page does, from its copy and the current book: the
/// amounts must be its own release's, whatever book is current now.
fn writePage(w: *Workload, held: *const Held) Error!void {
    const book = w.shelf.book() orelse return error.InvariantBroken;
    assert(held.snapshot.recipe.product >= 1000);
    var ask: address.Ask = .{ .product = held.snapshot.recipe.product };
    ask.efficiency = 0;
    held.snapshot.askOf(&ask, &w.mine_ask);
    w.job.init(1, &w.mine_ask);
    w.job.done = true;
    const view: page.View = .{ .book = book, .snapshot = &held.snapshot, .job = &w.job };
    const written = page.render(&w.page_buffer, &ask, &view);
    const at = held.snapshot.recipe.product - 1000;
    var expected: [48]u8 = undefined;
    const quantity = quantityOf(held.release, at, 0);
    // The page writes a comma every three digits; the quantity is under ten million.
    assert(quantity < 10_000_000);
    const cell = if (quantity >= 1_000_000)
        std.fmt.bufPrint(&expected, "<td>Mineral</td><td>{d},{d:0>3},{d:0>3}</td>", .{ quantity / 1_000_000, (quantity / 1000) % 1000, quantity % 1000 }) catch unreachable
    else
        std.fmt.bufPrint(&expected, "<td>Mineral</td><td>{d},{d:0>3}</td>", .{ quantity / 1000, quantity % 1000 }) catch unreachable;
    if (std.mem.find(u8, written, cell) == null) {
        std.debug.print("sim book: a page held across a fill shows another release's amounts\n", .{});
        return error.InvariantBroken;
    }
}

fn step(w: *Workload) Error!void {
    w.counts.steps += 1;
    const before = w.shelf.book();
    const stamp_before = if (before) |book| book.stamp else 0;
    switch (if (w.faults) w.random.uintLessThan(u8, 100) else 99) {
        0...3 => {
            w.release += 1;
            w.counts.releases += 1;
        },
        4 => if (w.storage.exchange != null and w.statement != 3) {
            w.counts.dropped += 1;
            finish(w, error.ExchangeFailed);
        },
        5 => if (!w.shelf.filling) {
            w.storage.full = true;
            w.counts.queue_full += 1;
        },
        6...30 => openPage(w),
        31...40 => w.held[w.random.uintLessThan(u32, held_max)] = null,
        else => {},
    }
    w.now += shelf_type.look_ns / 8;
    w.shelf.tick(w.now);
    try begin(w);
    try serve(w);
    try check(w, if (w.shelf.filling) before else null, stamp_before);
    mix(&w.counts.trace, @intFromBool(w.shelf.filling));
    mix(&w.counts.trace, if (w.shelf.book()) |book| book.stamp else 0);
}

/// With faults off, the next look must leave the book at the latest release.
fn settle(w: *Workload) Error!void {
    w.faults = false;
    var steps: u32 = 0;
    const fills = w.shelf.counts.fills + w.shelf.counts.unchanged;
    while (steps < steps_max) : (steps += 1) {
        try step(w);
        if (!w.shelf.filling and w.shelf.counts.fills + w.shelf.counts.unchanged > fills and w.shelf.book() != null and
            releaseOfBook(w.shelf.book().?).? == w.release) break;
    } else return error.InvariantBroken;
}

pub fn run(seed: u64) Error!Counts {
    const static = struct {
        var workload: Workload = undefined;
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0x1d84_0000_1d84_0000);
    const w = &static.workload;
    w.* = .{ .random = prng.random() };
    w.shelf.init(&w.storage, &w.books, &w.planner, w.now);
    var steps: u32 = 0;
    while (steps < steps_max) : (steps += 1) try step(w);
    try settle(w);
    w.counts.fills = w.shelf.counts.fills;
    w.counts.unchanged = w.shelf.counts.unchanged;
    w.counts.failures = w.shelf.counts.failures;
    assert(w.counts.steps >= steps_max);
    return w.counts;
}
