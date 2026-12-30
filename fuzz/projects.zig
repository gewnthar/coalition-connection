//! Fuzz target for the corporation projects reader (`cc.esi.projects`): a page of GET
//! /corporations/{id}/projects, and one project's details.
//!
//! Each iteration draws a page from a model: projects of every state, with or without a
//! reward, names of any characters (escaped or not, controls among them, long ones), IDs
//! in either case, the members the reader skips (configuration, contribution, an unknown
//! member), in any order, with space anywhere JSON allows, and a cursor as a string, a
//! number, or none. Written clean, the reader must give back exactly the model, a name cut
//! at a character's edge with its controls made spaces, and the cursor. One project is
//! also written as details, with or without an end, and must read back the same. Then the
//! page is broken one way: a named fault (a project past the page, a state ESI doesn't
//! name, a required field missing, a project given twice, a progress past the bound, a bad
//! cursor) must give its named error, and a cut at any byte or one byte changed must give
//! an error or a result inside every bound.
//!
//! The run fails with `error.LimitMissed` unless pages were read clean and each named
//! fault came up. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const projects = cc.esi.projects;
const Project = projects.Project;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { rows_many, state, field_missing, twice, progress, cursor };
const fault_count = std.enums.values(Fault).len;

/// Projects drawn with names of their own; the rest of a page past them are plain.
const rows_drawn_max: u32 = 6;
const body_size_max: u32 = (projects.page_rows_max + 1) * 512 + rows_drawn_max * 2048;

const Counts = struct {
    iterations: u32 = 0,
    clean: u32 = 0,
    details: u32 = 0,
    broken: u32 = 0,
    faults: [fault_count]u32 = @splat(0),
};

const State = struct {
    rows: [projects.page_rows_max + 1]Project = undefined,
    count: u32 = 0,
    raw: [rows_drawn_max][projects.name_size_max + 64]u8 = undefined,
    raw_len: [rows_drawn_max]u32 = @splat(0),
    upper: [projects.page_rows_max + 1]bool = @splat(false),
    cursor: projects.Cursor = .{},
    cursor_number: bool = false,
    out: [projects.page_rows_max]Project = undefined,
    out_cursor: projects.Cursor = .{},
    detail: Project = .{},
    body: [body_size_max]u8 = undefined,
};

const W = std.Io.Writer;

fn space(random: std.Random, w: *W) W.Error!void {
    assert(w.end <= w.buffer.len);
    const count = random.uintLessThan(u8, 3);
    for (0..count) |_| try w.writeByte(" \t\n"[random.uintLessThan(u8, 3)]);
    assert(count <= 2);
}

fn writeDate(w: *W, unix: i64) W.Error!void {
    assert(unix >= 0 and unix < 4_102_444_800);
    const days: u64 = @intCast(@divFloor(unix, 86_400));
    const seconds: u64 = @intCast(@mod(unix, 86_400));
    const epoch: std.time.epoch.EpochDay = .{ .day = @intCast(days) };
    const year_day = epoch.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    try w.print("\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\"", .{
        year_day.year, month_day.month.numeric(), month_day.day_index + 1, seconds / 3600, (seconds / 60) % 60, seconds % 60,
    });
}

fn drawProject(random: std.Random, state: *State, index: u32) void {
    assert(index <= projects.page_rows_max);
    const row = &state.rows[index];
    const reward = random.boolean();
    row.* = .{
        .state = random.enumValue(projects.State),
        .current = random.uintAtMost(u64, projects.progress_max),
        .desired = random.uintAtMost(u64, projects.progress_max),
        .reward_initial_cents = if (reward) random.uintAtMost(u64, 1_000_000_000) * 100 else 0,
        .reward_remaining_cents = if (reward) random.uintAtMost(u64, 1_000_000_000) * 100 + random.uintLessThan(u64, 100) else 0,
        .last_modified = @as(i64, random.uintLessThan(u32, 4_000_000_000)),
        .name_len = 0,
    };
    _ = std.fmt.bufPrint(&row.id, "{x:0>8}-{x:0>4}-{x:0>4}-{x:0>4}-{x:0>12}", .{
        random.int(u32), random.int(u16), random.int(u16), random.int(u16), (@as(u64, index) << 40) | random.int(u32),
    }) catch unreachable;
    state.upper[index] = random.boolean();
    if (index >= rows_drawn_max) return;
    const len = random.uintAtMost(u32, projects.name_size_max + 64);
    const raw = state.raw[index][0..len];
    // ASCII with controls, and a two-byte character now and then.
    var at: u32 = 0;
    while (at < len) : (at += 1) {
        if (at + 1 < len and random.uintLessThan(u8, 8) == 0) {
            raw[at] = 0xc3;
            raw[at + 1] = 0xa9;
            at += 1;
        } else raw[at] = random.uintLessThan(u8, 0x7f);
    }
    state.raw_len[index] = len;
}

/// What the reader keeps of a raw name: cut at a character's edge, controls made spaces.
fn cleanName(raw: []const u8, out: *Project) void {
    assert(raw.len <= projects.name_size_max + 64);
    var len: usize = @min(raw.len, projects.name_size_max);
    while (len < raw.len and len > 0 and raw[len] & 0xc0 == 0x80) len -= 1;
    for (raw[0..len], 0..) |byte, at| out.name[at] = if (byte < 0x20 or byte == 0x7f) ' ' else byte;
    out.name_len = @intCast(len);
    assert(std.unicode.utf8ValidateSlice(out.nameSlice()));
}

fn writeName(w: *W, raw: []const u8) W.Error!void {
    assert(raw.len <= projects.name_size_max + 64);
    try w.writeByte('"');
    for (raw) |byte| {
        switch (byte) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            0...0x1f => try w.print("\\u{x:0>4}", .{byte}),
            else => try w.writeByte(byte),
        }
    }
    try w.writeByte('"');
}

fn writeIsk(w: *W, cents: u64) W.Error!void {
    assert(cents <= cc.constants.contracts_isk_max * 100);
    if (cents % 100 == 0) try w.print("{d}", .{cents / 100}) else try w.print("{d}.{d:0>2}", .{ cents / 100, cents % 100 });
}

/// Writes project `index`, its members in a drawn order, with the details' end when
/// `expires` is given.
fn writeProject(random: std.Random, w: *W, state: *const State, index: u32, fault: ?Fault, expires: ?i64) W.Error!void {
    assert(index <= projects.page_rows_max);
    const row = &state.rows[index];
    const members = 9;
    var order: [members]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8 };
    random.shuffle(u8, &order);
    try w.writeByte('{');
    var first = true;
    for (order) |member| {
        // The fault for a missing field drops the state.
        if (fault == .field_missing and index == 0 and member == 2) continue;
        if (member == 4 and row.reward_initial_cents == 0 and row.reward_remaining_cents == 0) continue;
        if (member == 8 and expires == null) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try space(random, w);
        switch (member) {
            0 => {
                var id = row.id;
                if (state.upper[index]) {
                    for (&id) |*byte| byte.* = std.ascii.toUpper(byte.*);
                }
                try w.print("\"id\":\"{s}\"", .{&id});
            },
            1 => {
                try w.writeAll("\"name\":");
                if (index < rows_drawn_max) try writeName(w, state.raw[index][0..state.raw_len[index]]) else try w.writeAll("\"\"");
            },
            2 => try w.print("\"state\":\"{s}\"", .{if (fault == .state and index == 0) "Paused" else row.state.label()}),
            3 => try w.print("\"progress\":{{\"desired\":{d},\"current\":{d}}}", .{ row.desired, if (fault == .progress and index == 0) projects.progress_max + 1 else row.current }),
            4 => {
                try w.writeAll("\"reward\":{\"initial\":");
                try writeIsk(w, row.reward_initial_cents);
                try w.writeAll(",\"remaining\":");
                try writeIsk(w, row.reward_remaining_cents);
                try w.writeByte('}');
            },
            5 => {
                try w.writeAll("\"last_modified\":");
                try writeDate(w, row.last_modified);
            },
            6 => try w.writeAll("\"configuration\":{\"deliver_item\":{\"items\":[1,2]}}"),
            7 => try w.writeAll("\"contribution\":{\"submission_limit\":100,\"submission_multiplier\":1.5}"),
            8 => {
                try w.writeAll("\"details\":{\"career\":\"Explorer\",\"expires\":");
                try writeDate(w, expires.?);
                try w.writeAll(",\"description\":\"d\"}");
            },
            else => unreachable,
        }
        try space(random, w);
    }
    try w.writeByte('}');
    assert(!first);
}

fn writePage(random: std.Random, w: *W, state: *const State, fault: ?Fault) W.Error!void {
    assert(state.count <= projects.page_rows_max + 1);
    try w.writeAll("{\"projects\":[");
    for (0..state.count) |index| {
        if (index > 0) try w.writeByte(',');
        // The fault of a project given twice writes the first one again in place of the second.
        const which: u32 = if (fault == .twice and index == 1) 0 else @intCast(index);
        try writeProject(random, w, state, which, fault, null);
    }
    try w.writeByte(']');
    if (fault == .cursor) {
        try w.writeAll(",\"cursor\":{\"after\":\"a b\"}");
    } else if (state.cursor.slice()) |cursor| {
        if (state.cursor_number) try w.print(",\"cursor\":{{\"before\":\"x\",\"after\":{s}}}", .{cursor}) else try w.print(",\"cursor\":{{\"after\":\"{s}\",\"before\":\"x\"}}", .{cursor});
    }
    try w.writeByte('}');
    assert(w.end > 14);
}

fn expectedError(fault: Fault) projects.ParseError {
    const result: projects.ParseError = switch (fault) {
        .rows_many => error.RowsTooMany,
        .state => error.NameInvalid,
        .field_missing => error.FieldInvalid,
        .twice => error.Repeated,
        .progress => error.NumberInvalid,
        .cursor => error.CursorInvalid,
    };
    assert(@intFromError(result) != 0);
    return result;
}

fn same(a: *const Project, b: *const Project) bool {
    return std.mem.eql(u8, &a.id, &b.id) and a.state == b.state and a.current == b.current and a.desired == b.desired and
        a.reward_initial_cents == b.reward_initial_cents and a.reward_remaining_cents == b.reward_remaining_cents and
        a.last_modified == b.last_modified and a.expires == b.expires and std.mem.eql(u8, a.nameSlice(), b.nameSlice());
}

fn checkBounds(state: *const State, count: u32) Error!void {
    if (count > projects.page_rows_max) return error.Mismatch;
    for (state.out[0..count]) |*row| {
        if (!cc.esi.route.uuidValid(&row.id) or row.name_len > projects.name_size_max) return error.Mismatch;
        if (!std.unicode.utf8ValidateSlice(row.nameSlice())) return error.Mismatch;
        if (row.current > projects.progress_max or row.desired > projects.progress_max) return error.Mismatch;
    }
    if (state.out_cursor.len > projects.cursor_size_max) return error.Mismatch;
}

fn drawCursor(random: std.Random, state: *State) void {
    state.cursor.len = 0;
    state.cursor_number = false;
    switch (random.uintLessThan(u8, 3)) {
        0 => {},
        1 => {
            state.cursor_number = true;
            state.cursor.len = @intCast((std.fmt.bufPrint(&state.cursor.bytes, "{d}", .{random.int(u32)}) catch unreachable).len);
        },
        else => {
            const len = 1 + random.uintLessThan(u8, projects.cursor_size_max);
            // Visible ASCII but the quote and the backslash, which JSON would escape.
            for (state.cursor.bytes[0..len]) |*byte| byte.* = "AZaz09+/=-_.~!"[random.uintLessThan(u8, 14)];
            state.cursor.len = len;
        },
    }
    assert(state.cursor.len <= projects.cursor_size_max);
}

fn expected(state: *const State, index: usize) Project {
    var wanted = state.rows[index];
    if (index < rows_drawn_max) cleanName(state.raw[index][0..state.raw_len[index]], &wanted) else wanted.name_len = 0;
    return wanted;
}

fn step(random: std.Random, state: *State, counts: *Counts) Error!void {
    const fault: ?Fault = if (random.uintLessThan(u8, 3) == 0) random.enumValue(Fault) else null;
    state.count = if (fault == .rows_many) projects.page_rows_max + 1 else if (fault != null) 2 + random.uintLessThan(u32, rows_drawn_max - 1) else random.uintLessThan(u32, rows_drawn_max + 1);
    for (0..state.count) |index| drawProject(random, state, @intCast(index));
    drawCursor(random, state);
    var w: W = .fixed(&state.body);
    writePage(random, &w, state, fault) catch return error.Mismatch;
    const body = w.buffered();
    if (fault) |f| {
        counts.faults[@backingInt(f)] += 1;
        if (projects.parsePage(body, &state.out, &state.out_cursor)) |_| return error.Mismatch else |err| if (err != expectedError(f)) return error.Mismatch;
        return;
    }
    const count = projects.parsePage(body, &state.out, &state.out_cursor) catch return error.Mismatch;
    if (count != state.count) return error.Mismatch;
    for (0..count) |index| if (!same(&expected(state, index), &state.out[index])) return error.Mismatch;
    const got_cursor = state.out_cursor.slice() orelse "";
    const want_cursor = state.cursor.slice() orelse "";
    if (!std.mem.eql(u8, got_cursor, want_cursor)) return error.Mismatch;
    counts.clean += 1;
    if (count > 0) {
        // The first project as details, with or without an end.
        const expires: ?i64 = if (random.boolean()) @as(i64, random.uintLessThan(u32, 4_000_000_000)) else null;
        var dw: W = .fixed(&state.body);
        writeProject(random, &dw, state, 0, null, expires) catch return error.Mismatch;
        projects.parseDetail(dw.buffered(), &state.detail) catch return error.Mismatch;
        var wanted = expected(state, 0);
        wanted.expires = expires;
        if (!same(&wanted, &state.detail)) return error.Mismatch;
        counts.details += 1;
        w = .fixed(&state.body);
        writePage(random, &w, state, null) catch return error.Mismatch;
    }
    // Broken: cut at any byte, or one byte changed.
    const page = w.buffered();
    var length = page.len;
    if (random.boolean()) length = random.uintLessThan(usize, page.len) else state.body[random.uintLessThan(usize, page.len)] = random.int(u8);
    if (projects.parsePage(state.body[0..length], &state.out, &state.out_cursor)) |got| try checkBounds(state, got) else |_| {}
    counts.broken += 1;
}

pub fn run(seed: u64) Error!void {
    const static = struct {
        var state: State = .{};
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0x9e_0f_ec);
    const random = prng.random();
    var counts: Counts = .{};
    const iterations = cc.constants.fuzz_iterations_max / 16;
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        try step(random, &static.state, &counts);
    }
    if (counts.clean == 0 or counts.broken == 0 or counts.details == 0) return error.LimitMissed;
    for (counts.faults) |fault| if (fault == 0) return error.LimitMissed;
    std.debug.print("fuzz projects: {d} iterations, {d} clean, {d} details, {d} broken\n", .{ counts.iterations, counts.clean, counts.details, counts.broken });
}
