//! The book's two copies (roadmap core 84): pages read the whole current one while the
//! other fills.
//!
//! Job:
//!   `industry_book_first_wait_ns` after the start and every `industry_book_look_ns`
//!   after, one fill job (fill.zig) looks at whether a table the book reads changed
//!   since the current copy was filled, and if so fills the spare one. When it ends well the spare becomes current, at once and
//!   whole, and the log says how many things, items and products two make there are.
//!   Then every thing in it is worked out once, made all the way down (planner.zig), and
//!   what each kind of planet can make alone is counted (planets.zig), and
//!   the log says how many worked out, the longest and the widest chain, how many loop,
//!   and names each one refused. A
//!   failed or refused fill leaves the current copy and is logged; the next look comes
//!   at the usual time. Before the first fill ends well there is no book, and the page
//!   says so.
//!
//!   Generic over the storage (`submit(tag, exchange, now)`, `stopping`), whose end is
//!   handed back through `onDone`, so the simulator drives the same code.
//!
//! Limits (src/constants.zig):
//!   industry_book_look_ns, industry_book_first_wait_ns.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const driver = @import("../pg/driver.zig");
const book_type = @import("book.zig");
const fill = @import("fill.zig");
const planner_type = @import("planner.zig");
const planets = @import("planets.zig");
const by_hand = @import("by_hand.zig");

const Book = book_type.Book;
pub const look_ns = constants.industry_book_look_ns;
pub const first_wait_ns = constants.industry_book_first_wait_ns;

/// The tag the fill's jobs carry: below 16 bits, so never one of the login's.
pub const job_tag: u64 = 0x1d84;

comptime {
    assert(job_tag < 1 << 16);
    assert(job_tag != @import("../esi/industry_store.zig").job_tag);
    assert(job_tag != @import("../sde/store.zig").job_tag);
    assert(job_tag != @import("../esi/names_store.zig").job_tag);
    assert(job_tag != @import("../esi/affiliation_store.zig").job_tag);
    assert(job_tag != @import("../tokens/sweep.zig").job_tag);
    assert(job_tag != @import("../mail/sender.zig").job_tag);
    assert(job_tag != @import("../esi/online_sweep.zig").job_tag);
    assert(!@import("../esi/character_reads_store.zig").isJobTag(job_tag));
}

pub const Counts = struct {
    fills: u64 = 0,
    unchanged: u64 = 0,
    failures: u64 = 0,
};

pub fn Shelf(comptime Storage: type) type {
    return struct {
        const Self = @This();

        storage: *Storage,
        books: *[2]Book,
        /// Works out the survey of each fill; allocated at startup, shared with the page.
        planner: *planner_type.Planner,
        /// The copy pages read; null before the first fill ends well.
        current: ?u1,
        filling: bool,
        due_ns: u64,
        job: fill.Job,
        counts: Counts,

        /// `books` are allocated at startup and stay put; the first look is due after
        /// `first_wait_ns`.
        pub fn init(self: *Self, storage: *Storage, books: *[2]Book, planner: *planner_type.Planner, now: u64) void {
            self.* = .{ .storage = storage, .books = books, .planner = planner, .current = null, .filling = false, .due_ns = now + first_wait_ns, .job = undefined, .counts = .{} };
            books[0].clear();
            books[1].clear();
            planner.clear();
            assert(self.book() == null);
            assert(!self.filling);
        }

        /// The book pages read, or null before the first fill.
        pub fn book(self: *const Self) ?*const Book {
            const at = self.current orelse return null;
            assert(self.books[at].stamp != 0);
            assert(!self.filling or self.job.book != &self.books[at]);
            return &self.books[at];
        }

        /// Starts a look when one is due and none is out.
        pub fn tick(self: *Self, now: u64) void {
            assert(self.due_ns <= now + @max(look_ns, first_wait_ns) or self.filling);
            if (self.filling or now < self.due_ns or self.storage.stopping) return;
            const spare: u1 = if (self.current) |at| ~at else 0;
            const known = if (self.current) |at| self.books[at].stamp else 0;
            self.job.init(&self.books[spare], known);
            self.storage.submit(job_tag, self.job.exchange(), now) catch {
                // The driver's line is full: look again next time.
                self.due_ns = now + look_ns;
                return;
            };
            self.filling = true;
            assert(self.book() == null or self.book().? != self.job.book);
        }

        /// The driver ended the fill: the spare becomes current if it was filled.
        pub fn onDone(self: *Self, done: driver.Done, now: u64) void {
            assert(done.tag == job_tag);
            assert(self.filling);
            self.filling = false;
            self.due_ns = now + look_ns;
            const ended_well = if (done.result) |_| self.job.done and self.job.failure == null else |_| false;
            if (!ended_well) {
                self.counts.failures += 1;
                if (self.job.sqlstate) |state| {
                    std.log.warn("industry book: refused, SQLSTATE {s}", .{&state});
                } else if (self.job.failure) |err| {
                    std.log.warn("industry book: {t}", .{err});
                } else std.log.warn("industry book: the fill didn't end", .{});
                return;
            }
            if (self.job.unchanged) {
                self.counts.unchanged += 1;
                return;
            }
            const filled = self.job.book;
            self.current = if (filled == &self.books[0]) 0 else 1;
            self.counts.fills += 1;
            std.log.info("industry book: {d} things, {d} items, {d} groups; {d} made by two sources", .{
                filled.recipe_count, filled.item_count, filled.group_count, filled.duplicates,
            });
            const found = planner_type.survey(self.planner, filled);
            std.log.info("industry book: {d} chains worked out, {d} refused, {d} with a loop; longest {d} steps ({s}), widest {d} items ({s})", .{
                found.worked, found.refused,                       found.looping, found.longest, nameOrNone(filled, found.longest_of),
                found.widest, nameOrNone(filled, found.widest_of),
            });
            logPlanets(filled);
            assert(self.book().? == filled);
        }
    };
}

/// Logs how many things made on planets each kind of planet can make alone, or why they
/// can't be worked out.
fn logPlanets(book: *const Book) void {
    assert(book.recipe_count <= book_type.recipes_max);
    assert(by_hand.planet_types_count == 8);
    var survey: planets.Survey = .{};
    survey.fill(book) catch |err| {
        std.log.warn("industry book: things made on planets are not worked out: {t} at {s} ({d})", .{ err, nameOrNone(book, survey.refused_at), survey.refused_at });
        return;
    };
    const counts = planets.aloneCounts(&survey);
    std.log.info("industry book: {d} things made on planets; made alone on Barren {d}, Gas {d}, Ice {d}, Lava {d}, Oceanic {d}, Plasma {d}, Storm {d}, Temperate {d}", .{
        survey.count, counts[0], counts[1], counts[2], counts[3], counts[4], counts[5], counts[6], counts[7],
    });
}

fn nameOrNone(book: *const Book, type_id: u32) []const u8 {
    assert(book.recipe_count <= book_type.recipes_max);
    assert(book.item_count <= book_type.items_max);
    if (type_id == 0) return "none";
    return book.nameOf(type_id);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
/// The first look's time in the tests: the shelf starts at 1.
const t0 = 1 + first_wait_ns;
const query = @import("../pg/query.zig");
const wire = @import("../pg/wire.zig");
const Backend = @import("../tokens/test_backend.zig").Backend;

const TestStorage = struct {
    stopping: bool = false,
    full: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(storage: *TestStorage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == job_tag);
        assert(now < std.math.maxInt(u64));
        if (storage.full) return error.QueueFull;
        assert(storage.exchange == null);
        storage.exchange = exchange;
    }
};

/// A data row of raw fields (null for SQL NULL), as Postgres sends it in binary.
pub fn testRow(backend: *Backend, fields: []const ?[]const u8) void {
    assert(fields.len <= 16);
    assert(backend.length < backend.buffer.len);
    var body: [1024]u8 = undefined;
    std.mem.writeInt(i16, body[0..2], @intCast(fields.len), .big);
    var at: usize = 2;
    for (fields) |field| {
        if (field) |bytes| {
            std.mem.writeInt(i32, body[at..][0..4], @intCast(bytes.len), .big);
            @memcpy(body[at + 4 ..][0..bytes.len], bytes);
            at += 4 + bytes.len;
        } else {
            std.mem.writeInt(i32, body[at..][0..4], -1, .big);
            at += 4;
        }
    }
    backend.message('D', body[0..at]);
}

pub fn int8(value: i64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .big);
    return bytes;
}

pub fn int2(value: i16) [2]u8 {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &bytes, value, .big);
    return bytes;
}

fn oids(comptime S: type) [S.column_types.len]i32 {
    var out: [S.column_types.len]i32 = undefined;
    for (S.column_types, 0..) |column, at| out[at] = @backingInt(column);
    return out;
}

const Run = struct {
    storage: TestStorage = .{},
    shelf: Shelf(TestStorage) = undefined,
    books: [2]Book = .{ .{}, .{} },
    /// Undefined, as one just allocated is: the shelf clears it.
    planner: planner_type.Planner = undefined,
    buffer: [64 * 1024]u8 = undefined,
    writer: wire.Writer = undefined,

    fn look(run: *Run, now: u64, backend: *const Backend) !void {
        assert(backend.length > 0);
        assert(run.storage.exchange == null);
        run.shelf.tick(now);
        const exchange = run.storage.exchange.?;
        run.writer = .init(&run.buffer);
        try exchange.start(exchange.context, &run.writer);
        _ = try backend.feed(exchange.context, exchange.receive, &run.writer);
        run.storage.exchange = null;
        run.shelf.onDone(.{ .tag = job_tag, .result = {} }, now);
    }
};

fn stampRow(backend: *Backend, versions: []const u8, prices: i64) void {
    backend.head(&oids(fill.Stamp));
    testRow(backend, &.{ versions, &int8(prices) });
    backend.end("SELECT 1\x00");
}

fn fillRows(backend: *Backend) void {
    backend.head(&oids(fill.Recipes));
    testRow(backend, &.{ &int8(587), &int8(691), &int2(0), &int8(1), &int8(6000), "34:32000,35:6000,36:2500,37:500", "3380:1" });
    testRow(backend, &.{ &int8(587), &int8(700), &int2(0), &int8(1), &int8(6000), "34:1", "" });
    testRow(backend, &.{ &int8(16679), &int8(46209), &int2(1), &int8(3000), &int8(10800), "4051:5,16659:100,16662:100", "45746:3" });
    backend.end("SELECT 3\x00");
    backend.head(&oids(fill.Items));
    testRow(backend, &.{ &int8(34), "Tritanium", &int8(18), "Mineral", &int8(10_000), &int8(500), &int8(450) });
    testRow(backend, &.{ &int8(587), "Rifter", &int8(25), "Frigate", &int8(2_500_000_000), null, &int8(40_000_000) });
    testRow(backend, &.{ &int8(16679), null, &int8(429), null, null, null, null });
    backend.end("SELECT 3\x00");
}

const static = struct {
    var run: Run = .{};
};

test "shelf: a fill becomes current whole, and an unchanged stamp leaves it" {
    const run = &static.run;
    run.* = .{};
    run.shelf.init(&run.storage, &run.books, &run.planner, 1);
    try testing.expect(run.shelf.book() == null);
    // Not before the first wait.
    run.shelf.tick(first_wait_ns);
    try testing.expect(run.storage.exchange == null);
    var backend: Backend = .{};
    stampRow(&backend, "blueprints=1@5", 7);
    fillRows(&backend);
    try run.look(t0, &backend);
    const book = run.shelf.book().?;
    try testing.expectEqual(@as(u32, 2), book.recipe_count);
    try testing.expectEqual(@as(u32, 1), book.duplicates);
    try testing.expectEqual(@as(u32, 691), book.recipeOf(587).?.source);
    try testing.expectEqualStrings("Frigate", book.groupName(book.itemOf(587).?.group_id));
    try testing.expectEqual(@as(?u64, null), book.itemOf(587).?.average_cents);
    try testing.expectEqualStrings("", book.nameOf(16679));
    try testing.expect(std.mem.find(u8, run.writer.written(), "ORDER BY product, source") != null);
    // Not due yet: nothing is asked.
    run.shelf.tick(t0 + 1);
    try testing.expect(run.storage.exchange == null);
    backend = .{};
    stampRow(&backend, "blueprints=1@5", 7);
    try run.look(t0 + look_ns, &backend);
    try testing.expectEqual(@as(u64, 1), run.shelf.counts.unchanged);
    try testing.expect(run.shelf.book().? == book);
    // New prices fill the other copy, which then becomes current.
    backend = .{};
    stampRow(&backend, "blueprints=1@5", 8);
    fillRows(&backend);
    try run.look(t0 + 2 * look_ns, &backend);
    try testing.expect(run.shelf.book().? != book);
    try testing.expectEqual(@as(u64, 2), run.shelf.counts.fills);
}

test "shelf: a fill that fails leaves the current copy" {
    const run = &static.run;
    run.* = .{};
    run.shelf.init(&run.storage, &run.books, &run.planner, 1);
    var backend: Backend = .{};
    stampRow(&backend, "a", 1);
    fillRows(&backend);
    try run.look(t0, &backend);
    const book = run.shelf.book().?;
    backend = .{};
    stampRow(&backend, "b", 1);
    backend.head(&oids(fill.Recipes));
    testRow(&backend, &.{ &int8(587), &int8(691), &int2(3), &int8(1), &int8(6000), "", "" });
    run.shelf.tick(t0 + look_ns);
    const exchange = run.storage.exchange.?;
    run.writer = .init(&run.buffer);
    try exchange.start(exchange.context, &run.writer);
    try testing.expectError(error.ExchangeFailed, backend.feed(exchange.context, exchange.receive, &run.writer));
    run.storage.exchange = null;
    run.shelf.onDone(.{ .tag = job_tag, .result = error.ExchangeFailed }, t0 + look_ns);
    try testing.expectEqual(error.ValueInvalid, run.shelf.job.failure.?);
    try testing.expect(run.shelf.book().? == book);
    try testing.expectEqual(@as(u64, 1), run.shelf.counts.failures);
    // A full line: the look waits for the next time.
    run.storage.full = true;
    run.shelf.tick(t0 + 2 * look_ns);
    try testing.expect(!run.shelf.filling);
    try testing.expectEqual(t0 + 3 * look_ns, run.shelf.due_ns);
}

test "shelf: a stamp missing fails the fill and leaves no book" {
    const run = &static.run;
    run.* = .{};
    run.shelf.init(&run.storage, &run.books, &run.planner, 1);
    var backend: Backend = .{};
    backend.head(&oids(fill.Stamp));
    backend.end("SELECT 0\x00");
    run.shelf.tick(t0);
    const exchange = run.storage.exchange.?;
    run.writer = .init(&run.buffer);
    try exchange.start(exchange.context, &run.writer);
    try testing.expectError(error.ExchangeFailed, backend.feed(exchange.context, exchange.receive, &run.writer));
    try testing.expectEqual(error.RowsInvalid, run.shelf.job.failure.?);
    run.storage.exchange = null;
    run.shelf.onDone(.{ .tag = job_tag, .result = error.ExchangeFailed }, t0);
    try testing.expect(run.shelf.book() == null);
    _ = query;
}
