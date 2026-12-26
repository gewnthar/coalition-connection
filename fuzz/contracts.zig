//! Fuzz target for the contracts reader (`cc.esi.contracts`): a page of GET
//! /characters/{id}/contracts or GET /corporations/{id}/contracts.
//!
//! Each iteration draws a page from a model: contracts of every type, status and
//! availability, with or without each field ESI sometimes leaves out, titles of any
//! characters (escaped or not, controls among them, long ones), and the members the reader
//! skips (buyout, locations, an unknown member), in any order, with space anywhere JSON
//! allows. Written clean, the reader must give back exactly the model, a title cut at a
//! character's edge with its controls made spaces. Then the same page is broken one way: a
//! named fault (a contract past the page, a status ESI doesn't name, a required field
//! missing, a contract given twice, an amount past the bound, a bad date) must give its
//! named error, and a cut at any byte or one byte changed must give an error or a result
//! inside every bound.
//!
//! The run fails with `error.LimitMissed` unless pages were read clean and each named
//! fault came up. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const contracts = cc.esi.contracts;
const Contract = contracts.Contract;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { rows_many, status, field_missing, twice, amount, date };
const fault_count = std.enums.values(Fault).len;

/// Contracts drawn for a page, but for the fault past the page.
const rows_drawn_max: u32 = 8;
const body_size_max: u32 = (contracts.page_rows_max + 1) * 640 + rows_drawn_max * 2048;

const Counts = struct {
    iterations: u32 = 0,
    clean: u32 = 0,
    broken: u32 = 0,
    faults: [fault_count]u32 = @splat(0),
};

const State = struct {
    rows: [contracts.page_rows_max + 1]Contract = undefined,
    count: u32 = 0,
    /// Each drawn title as written, before the reader cleans it.
    raw: [rows_drawn_max][contracts.title_size_max + 64]u8 = undefined,
    raw_len: [rows_drawn_max]u32 = @splat(0),
    out: [contracts.page_rows_max]Contract = undefined,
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

/// Draws contract `index`; titles only for the first `rows_drawn_max`.
fn drawContract(random: std.Random, state: *State, index: u32) void {
    assert(index <= contracts.page_rows_max);
    const row = &state.rows[index];
    row.* = .{
        .contract_id = 1 + index * 7 + random.uintLessThan(u32, 7),
        .issuer_id = 1 + random.uintLessThan(u32, cc.esi.route.id_max),
        .issuer_corporation_id = 1 + random.uintLessThan(u32, cc.esi.route.id_max),
        .assignee_id = if (random.boolean()) 0 else random.uintLessThan(u32, cc.esi.route.id_max) + 1,
        .acceptor_id = if (random.boolean()) 0 else random.uintLessThan(u32, cc.esi.route.id_max) + 1,
        .for_corporation = random.boolean(),
        .type = random.enumValue(contracts.Type),
        .status = random.enumValue(contracts.Status),
        .availability = random.enumValue(contracts.Availability),
        // Up to a billion ISK: written with its cents, it reads back exactly.
        .price_cents = if (random.boolean()) random.uintLessThan(u64, 100_000_000_000) else 0,
        .reward_cents = if (random.boolean()) random.uintLessThan(u64, 1_000_000_000_00) else 0,
        .collateral_cents = 0,
        .volume = @as(f64, @floatFromInt(random.uintLessThan(u32, 1_000_000))) / 4,
        .days_to_complete = if (random.boolean()) random.uintLessThan(u16, contracts.days_max + 1) else 0,
        .issued = random.intRangeAtMost(i64, 0, 4_000_000_000),
        .expires = random.intRangeAtMost(i64, 0, 4_000_000_000),
        .accepted = if (random.boolean()) random.intRangeAtMost(i64, 0, 4_000_000_000) else null,
        .completed = if (random.boolean()) random.intRangeAtMost(i64, 0, 4_000_000_000) else null,
    };
    if (index >= rows_drawn_max) return;
    // A title of up to a bound and a bit more: ASCII, controls, and characters of two to
    // four bytes.
    const pieces = [_][]const u8{ "a", "Z", " ", "\x01", "\t", "\u{e9}", "\u{20ac}", "\u{1f680}", "\"", "\\" };
    var raw: W = .fixed(&state.raw[index]);
    const target = random.uintLessThan(u32, contracts.title_size_max + 40);
    var steps: u32 = 0;
    while (steps < contracts.title_size_max + 64 and raw.end + 4 <= target and raw.end + 4 <= raw.buffer.len) : (steps += 1) {
        raw.writeAll(pieces[random.uintLessThan(usize, pieces.len)]) catch unreachable;
    }
    state.raw_len[index] = @intCast(raw.end);
}

/// What the reader keeps of a raw title: cut at a character's edge, controls made spaces.
fn cleanTitle(raw: []const u8, out: *Contract) void {
    assert(raw.len <= contracts.title_size_max + 64);
    var len: usize = @min(raw.len, contracts.title_size_max);
    while (len < raw.len and len > 0 and raw[len] & 0xc0 == 0x80) len -= 1;
    for (raw[0..len], 0..) |byte, at| out.title[at] = if (byte < 0x20 or byte == 0x7f) ' ' else byte;
    out.title_len = @intCast(len);
    assert(std.unicode.utf8ValidateSlice(out.titleSlice()));
}

fn writeTitle(random: std.Random, w: *W, raw: []const u8) W.Error!void {
    assert(raw.len <= contracts.title_size_max + 64);
    try w.writeByte('"');
    for (raw) |byte| {
        switch (byte) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            0...0x1f => try w.print("\\u{x:0>4}", .{byte}),
            else => if (byte == 'a' and random.boolean()) try w.writeAll("\\u0061") else try w.writeByte(byte),
        }
    }
    try w.writeByte('"');
}

fn writeIsk(w: *W, cents: u64) W.Error!void {
    assert(cents <= contracts.isk_max * 100);
    try w.print("{d}.{d:0>2}", .{ cents / 100, cents % 100 });
}

fn writeContract(random: std.Random, w: *W, state: *const State, index: u32, fault: ?Fault) W.Error!void {
    const row = &state.rows[index];
    assert(index <= contracts.page_rows_max);
    const Member = enum(u8) { id, issuer, issuer_corp, assignee, acceptor, for_corp, type, status, availability, issued, expires, price, reward, collateral, volume, days, accepted, completed, title, buyout, start, unknown };
    var order: [std.enums.values(Member).len]Member = std.enums.values(Member)[0..].*;
    random.shuffle(Member, &order);
    try w.writeByte('{');
    var first = true;
    for (order) |member| {
        // The named faults that change a field.
        if (fault == .field_missing and member == .issuer) continue;
        if (member == .accepted and row.accepted == null) continue;
        if (member == .completed and row.completed == null) continue;
        if (member == .title and (index >= rows_drawn_max)) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try space(random, w);
        switch (member) {
            .id => try w.print("\"contract_id\":{d}", .{row.contract_id}),
            .issuer => try w.print("\"issuer_id\":{d}", .{row.issuer_id}),
            .issuer_corp => try w.print("\"issuer_corporation_id\":{d}", .{row.issuer_corporation_id}),
            .assignee => try w.print("\"assignee_id\":{d}", .{row.assignee_id}),
            .acceptor => try w.print("\"acceptor_id\":{d}", .{row.acceptor_id}),
            .for_corp => try w.print("\"for_corporation\":{s}", .{if (row.for_corporation) "true" else "false"}),
            .type => try w.print("\"type\":\"{s}\"", .{@tagName(row.type)}),
            .status => if (fault == .status) try w.writeAll("\"status\":\"expired\"") else try w.print("\"status\":\"{s}\"", .{@tagName(row.status)}),
            .availability => try w.print("\"availability\":\"{s}\"", .{@tagName(row.availability)}),
            .issued => if (fault == .date) try w.writeAll("\"date_issued\":\"2026-13-01T00:00:00Z\"") else {
                try w.writeAll("\"date_issued\":");
                try writeDate(w, row.issued);
            },
            .expires => {
                try w.writeAll("\"date_expired\":");
                try writeDate(w, row.expires);
            },
            .accepted => {
                try w.writeAll("\"date_accepted\":");
                try writeDate(w, row.accepted.?);
            },
            .completed => {
                try w.writeAll("\"date_completed\":");
                try writeDate(w, row.completed.?);
            },
            .price => if (fault == .amount) try w.writeAll("\"price\":1e16") else {
                try w.writeAll("\"price\":");
                try writeIsk(w, row.price_cents);
            },
            .reward => {
                try w.writeAll("\"reward\":");
                try writeIsk(w, row.reward_cents);
            },
            .collateral => try w.writeAll("\"collateral\":0"),
            .volume => try w.print("\"volume\":{d}", .{row.volume}),
            .days => try w.print("\"days_to_complete\":{d}", .{row.days_to_complete}),
            .title => {
                try w.writeAll("\"title\":");
                try writeTitle(random, w, state.raw[index][0..state.raw_len[index]]);
            },
            .buyout => try w.writeAll("\"buyout\":12.5"),
            .start => try w.writeAll("\"start_location_id\":60003760"),
            .unknown => try w.writeAll("\"later\":{\"a\":[1,2]}"),
        }
        try space(random, w);
    }
    try w.writeByte('}');
}

fn writePage(random: std.Random, w: *W, state: *const State, fault: ?Fault) W.Error!void {
    assert(state.count <= contracts.page_rows_max + 1);
    try w.writeByte('[');
    for (0..state.count) |index| {
        if (index > 0) try w.writeByte(',');
        try space(random, w);
        // The fault shows on the last contract, or as the first given again.
        const faulty = index + 1 == state.count;
        if (fault == .twice and faulty) {
            try writeContract(random, w, state, 0, null);
        } else try writeContract(random, w, state, @intCast(index), if (faulty and fault != .rows_many and fault != .twice) fault else null);
    }
    try w.writeByte(']');
}

fn expectedError(fault: Fault) contracts.ParseError {
    const err: contracts.ParseError = switch (fault) {
        .rows_many => error.RowsTooMany,
        .status => error.NameInvalid,
        .field_missing => error.FieldInvalid,
        .twice => error.Repeated,
        .amount => error.NumberInvalid,
        .date => error.DateInvalid,
    };
    assert(err != error.AnswerSyntax);
    return err;
}

fn same(a: *const Contract, b: *const Contract) bool {
    assert(a.contract_id >= 1);
    assert(b.title_len <= contracts.title_size_max);
    return a.contract_id == b.contract_id and a.issuer_id == b.issuer_id and a.issuer_corporation_id == b.issuer_corporation_id and
        a.assignee_id == b.assignee_id and a.acceptor_id == b.acceptor_id and a.for_corporation == b.for_corporation and
        a.type == b.type and a.status == b.status and a.availability == b.availability and a.price_cents == b.price_cents and
        a.reward_cents == b.reward_cents and a.volume == b.volume and a.days_to_complete == b.days_to_complete and
        a.issued == b.issued and a.expires == b.expires and std.meta.eql(a.accepted, b.accepted) and
        std.meta.eql(a.completed, b.completed) and std.mem.eql(u8, a.titleSlice(), b.titleSlice());
}

fn checkBounds(state: *const State, count: u32) Error!void {
    if (count > contracts.page_rows_max) return error.Mismatch;
    for (state.out[0..count]) |*row| {
        if (row.contract_id == 0 or row.title_len > contracts.title_size_max) return error.Mismatch;
        if (!std.unicode.utf8ValidateSlice(row.titleSlice())) return error.Mismatch;
        if (row.price_cents > contracts.isk_max * 100 or row.volume > contracts.volume_max) return error.Mismatch;
    }
}

fn step(random: std.Random, state: *State, counts: *Counts) Error!void {
    const fault: ?Fault = if (random.uintLessThan(u8, 3) == 0) random.enumValue(Fault) else null;
    state.count = if (fault == .rows_many) contracts.page_rows_max + 1 else if (fault != null) 2 + random.uintLessThan(u32, rows_drawn_max - 1) else random.uintLessThan(u32, rows_drawn_max + 1);
    for (0..state.count) |index| drawContract(random, state, @intCast(index));
    var w: W = .fixed(&state.body);
    writePage(random, &w, state, fault) catch return error.Mismatch;
    const body = w.buffered();
    if (fault) |f| {
        counts.faults[@backingInt(f)] += 1;
        if (contracts.parsePage(body, &state.out)) |_| return error.Mismatch else |err| if (err != expectedError(f)) return error.Mismatch;
        return;
    }
    const count = contracts.parsePage(body, &state.out) catch return error.Mismatch;
    if (count != state.count) return error.Mismatch;
    for (0..count) |index| {
        var wanted = state.rows[index];
        if (index < rows_drawn_max) cleanTitle(state.raw[index][0..state.raw_len[index]], &wanted) else wanted.title_len = 0;
        if (!same(&wanted, &state.out[index])) return error.Mismatch;
    }
    counts.clean += 1;
    // Broken: cut at any byte, or one byte changed.
    var length = body.len;
    if (random.boolean()) length = random.uintLessThan(usize, body.len) else state.body[random.uintLessThan(usize, body.len)] = random.int(u8);
    if (contracts.parsePage(state.body[0..length], &state.out)) |got| try checkBounds(state, got) else |_| {}
    counts.broken += 1;
}

pub fn run(seed: u64) Error!void {
    const static = struct {
        var state: State = .{};
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0xc0_7a_c7);
    const random = prng.random();
    var counts: Counts = .{};
    const iterations = cc.constants.fuzz_iterations_max / 16;
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        try step(random, &static.state, &counts);
    }
    if (counts.clean == 0 or counts.broken == 0) return error.LimitMissed;
    for (counts.faults) |fault| if (fault == 0) return error.LimitMissed;
    std.debug.print("fuzz contracts: {d} iterations, {d} clean, {d} broken\n", .{ counts.iterations, counts.clean, counts.broken });
}
