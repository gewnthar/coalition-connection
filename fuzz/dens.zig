//! Fuzz target for the mercenary den readers (`cc.esi.dens`): GET
//! /characters/{character_id}/structures/mercenary-dens and its detail, and GET
//! /characters/{character_id}/mercenary-tactical-operations and its detail.
//!
//! Each iteration draws, from a model, a list of dens and one of operations, each up to its
//! limit, and one den's and one operation's detail with every state and level ESI names or
//! a word it doesn't, a reinforcement or none, members the readers skip and space anywhere
//! JSON allows. Written clean, each reader must give back exactly the model, a word ESI
//! doesn't name as `unknown`. Then one answer is broken one way: a named fault (one past
//! the limit, a required member missing, a den or operation given twice, an ID out of
//! range, an amount out of range, a bad date) must give its named error, and a cut at any
//! byte or one byte changed must give an error or a result inside every bound.
//!
//! The run fails with `error.LimitMissed` unless answers were read clean, lists at the
//! limit among them, and each named fault came up. Every loop is bounded; a failing seed
//! replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const dens = cc.esi.dens;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { too_many, field_missing, twice, id, amount, date };
const fault_count = std.enums.values(Fault).len;
const body_size_max: u32 = 8 * 1024;
const state_words = [_][]const u8{ "Unspecified", "Running", "Paused", "Disabled", "Sleeping" };
const level_words = [_][]const u8{ "Unspecified", "Level0", "Level1", "Level2", "Level3", "Level4", "Level9" };
const operation_words = [_][]const u8{ "Unspecified", "Available", "Started", "Completed", "Expired", "Removed", "Postponed" };

comptime {
    assert(state_words.len == std.enums.values(dens.State).len);
    assert(level_words.len == std.enums.values(dens.Level).len);
    assert(operation_words.len == std.enums.values(dens.OperationState).len);
}

const Counts = struct {
    iterations: u32 = 0,
    clean: u32 = 0,
    full: u32 = 0,
    broken: u32 = 0,
    faults: [fault_count]u32 = @splat(0),
};

const State = struct {
    listed: [dens.dens_max + 1]dens.Listed = undefined,
    listed_out: [dens.dens_max]dens.Listed = undefined,
    operations: [dens.operations_max + 1]dens.OperationListed = undefined,
    operations_out: [dens.operations_max]dens.OperationListed = undefined,
    den: dens.Den = .{},
    operation: dens.Operation = .{},
    body: [body_size_max]u8 = undefined,
};

const W = std.Io.Writer;

fn space(random: std.Random, w: *W) W.Error!void {
    if (random.uintLessThan(u8, 8) == 0) try w.writeAll(if (random.boolean()) " " else "\n\t");
}

fn writeDate(w: *W, time: i64) W.Error!void {
    assert(time >= 0);
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(time) };
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    const start = w.end;
    try w.print("\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\"", .{
        day.year,                month.month.numeric(),      month.day_index + 1,
        clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute(),
    });
    assert(w.end - start == 22);
}

fn drawUuid(random: std.Random, out: *[dens.uuid_size]u8, index: u32) void {
    const hex = "0123456789abcdef";
    for (out, 0..) |*byte, at| byte.* = if (at == 8 or at == 13 or at == 18 or at == 23) '-' else hex[random.uintLessThan(u8, 16)];
    // The last digits number it, so no two in one list are the same.
    out[34] = hex[index / 16];
    out[35] = hex[index % 16];
    assert(cc.esi.route.uuidValid(out));
}

fn drawLists(random: std.Random, state: *State, dens_count: u32, operations_count: u32) void {
    assert(dens_count <= dens.dens_max + 1 and operations_count <= dens.operations_max + 1);
    for (state.listed[0..dens_count], 0..) |*den, at| {
        den.* = .{ .id = random.intRangeAtMost(u64, 1, dens.item_id_max / 64) * 32 + at + 1, .planet_id = random.intRangeAtMost(u32, 1, dens.id_max) };
    }
    for (state.operations[0..operations_count], 0..) |*operation, at| {
        drawUuid(random, &operation.id, @intCast(at));
        operation.den_id = random.intRangeAtMost(u64, 1, dens.item_id_max);
    }
}

fn writeDens(random: std.Random, state: *const State, count: u32, fault: ?Fault, w: *W) W.Error!void {
    // A den given twice repeats the first, so it is never the first.
    const faulted = if (fault == .twice) count - 1 else random.uintLessThan(u32, @max(count, 1));
    try w.writeAll("{\"x\":[1],\"mercenary_dens\":[");
    for (state.listed[0..count], 0..) |*den, at| {
        if (at > 0) try w.writeByte(',');
        try space(random, w);
        const broken = at == faulted;
        const id: u64 = if (broken and fault == .id) 0 else if (broken and fault == .twice) state.listed[0].id else den.id;
        if (broken and fault == .field_missing) {
            try w.print("{{\"id\":{d}}}", .{id});
        } else if (random.boolean()) {
            try w.print("{{\"id\":{d},\"planet_id\":{d}}}", .{ id, den.planet_id });
        } else try w.print("{{\"planet_id\":{d},\"other\":\"x\",\"id\":{d}}}", .{ den.planet_id, id });
    }
    try w.writeAll("]}");
}

fn writeOperations(random: std.Random, state: *const State, count: u32, fault: ?Fault, w: *W) W.Error!void {
    const faulted = if (fault == .twice) count - 1 else random.uintLessThan(u32, @max(count, 1));
    try w.writeAll("{\"operations\":[");
    for (state.operations[0..count], 0..) |*operation, at| {
        if (at > 0) try w.writeByte(',');
        try space(random, w);
        const broken = at == faulted;
        const id: []const u8 = if (broken and fault == .twice) &state.operations[0].id else &operation.id;
        if (broken and fault == .field_missing) {
            try w.print("{{\"mercenary_den_id\":{d}}}", .{operation.den_id});
        } else if (broken and fault == .id) {
            try w.print("{{\"id\":\"{s}x\",\"mercenary_den_id\":{d}}}", .{ id[0..35], operation.den_id });
        } else try w.print("{{\"id\":\"{s}\",\"mercenary_den_id\":{d}}}", .{ id, operation.den_id });
    }
    try w.writeAll("]}");
}

fn drawDen(random: std.Random, den: *dens.Den) void {
    den.* = .{
        .id = random.intRangeAtMost(u64, 1, dens.item_id_max),
        .type_id = random.intRangeAtMost(u32, 1, dens.id_max),
        .state = random.enumValue(dens.State),
        .skyhook_id = random.intRangeAtMost(u64, 1, dens.item_id_max),
        .skyhook_corporation_id = random.intRangeAtMost(u32, 1, dens.id_max),
        .skyhook_planet_id = random.intRangeAtMost(u32, 1, dens.id_max),
        .infomorphs = random.intRangeAtMost(i64, 0, dens.amount_max),
        .anarchy = random.intRangeAtMost(i64, 0, 1000),
        .anarchy_level = random.enumValue(dens.Level),
        .development = random.intRangeAtMost(i64, 0, dens.amount_max),
        .development_level = random.enumValue(dens.Level),
        .reinforced_until = if (random.boolean()) random.intRangeAtMost(i64, 1_600_000_000, 2_000_000_000) else null,
    };
}

fn writeDen(random: std.Random, den: *const dens.Den, fault: ?Fault, w: *W) W.Error!void {
    try w.print("{{\"id\":{d},", .{if (fault == .id) 0 else den.id});
    if (fault != .field_missing) try w.print("\"type_id\":{d},", .{den.type_id});
    try space(random, w);
    try w.print("\"state\":\"{s}\",\"skyhook\":{{\"id\":{d},\"corporation_id\":{d},\"planet_id\":{d}}},", .{
        state_words[@backingInt(den.state)], den.skyhook_id, den.skyhook_corporation_id, den.skyhook_planet_id,
    });
    try w.print("\"infomorphs\":{{\"amount\":{d}}},", .{if (fault == .amount) dens.amount_max + 1 else den.infomorphs});
    try w.print("\"evolution\":{{\"development\":{{\"level\":\"{s}\",\"amount\":{d}}},\"anarchy\":{{\"amount\":{d},\"level\":\"{s}\"}}}}", .{
        level_words[@backingInt(den.development_level)], den.development, den.anarchy, level_words[@backingInt(den.anarchy_level)],
    });
    if (den.reinforced_until) |end| {
        try w.writeAll(",\"reinforcement_timer\":{\"end\":");
        if (fault == .date) try w.writeAll("\"soon\"") else try writeDate(w, end);
        try w.writeByte('}');
    } else if (fault == .date) try w.writeAll(",\"reinforcement_timer\":{\"end\":\"2026-12-31\"}");
    try w.writeByte('}');
}

fn drawOperation(random: std.Random, operation: *dens.Operation) void {
    operation.* = .{
        .dungeon_type_id = random.intRangeAtMost(u32, 1, dens.id_max),
        .expires = random.intRangeAtMost(i64, 1_600_000_000, 2_000_000_000),
        .state = random.enumValue(dens.OperationState),
    };
    drawUuid(random, &operation.id, random.uintLessThan(u8, 200));
}

fn writeOperation(random: std.Random, operation: *const dens.Operation, fault: ?Fault, w: *W) W.Error!void {
    try w.print("{{\"mercenary_den_id\":7,\"id\":\"{s}\",", .{&operation.id});
    try space(random, w);
    if (fault != .field_missing) try w.print("\"state\":\"{s}\",", .{operation_words[@backingInt(operation.state)]});
    try w.writeAll("\"expires\":");
    if (fault == .date) try w.writeAll("\"2026-12-30 10:00:00\"") else try writeDate(w, operation.expires);
    try w.print(",\"dungeon_type_id\":{d}}}", .{if (fault == .id) @as(u64, dens.id_max) + 1 else operation.dungeon_type_id});
}

/// Whatever a broken answer gives back is an error or values inside every bound.
fn checkBounded(state: *State, which: u8, body: []const u8) Error!void {
    switch (which) {
        0 => {
            const count = dens.parseDens(body, &state.listed_out) catch return;
            if (count > dens.dens_max) return error.Mismatch;
            for (state.listed_out[0..count]) |den| if (den.id == 0 or den.planet_id == 0 or den.planet_id > dens.id_max) return error.Mismatch;
        },
        1 => {
            const count = dens.parseOperations(body, &state.operations_out) catch return;
            if (count > dens.operations_max) return error.Mismatch;
            for (state.operations_out[0..count]) |*operation| if (!cc.esi.route.uuidValid(&operation.id) or operation.den_id == 0) return error.Mismatch;
        },
        2 => {
            dens.parseDen(body, &state.den) catch return;
            if (state.den.id == 0 or state.den.type_id == 0 or state.den.infomorphs < 0 or state.den.infomorphs > dens.amount_max) return error.Mismatch;
            if (state.den.anarchy > dens.amount_max or state.den.development > dens.amount_max) return error.Mismatch;
        },
        else => {
            dens.parseOperation(body, &state.operation) catch return;
            if (state.operation.dungeon_type_id == 0 or state.operation.expires < 0) return error.Mismatch;
        },
    }
}

fn expected(fault: Fault, which: u8) ?dens.ParseError {
    assert(which < 4);
    return switch (fault) {
        .too_many => if (which < 2) error.TooMany else null,
        .field_missing => error.FieldInvalid,
        .twice => if (which < 2) error.Repeated else null,
        .id => error.IdInvalid,
        .amount => if (which == 2) error.NumberInvalid else null,
        .date => if (which >= 2) error.DateInvalid else null,
    };
}

/// Reads `body` as answer `which`, checking it against the model when it is clean, and
/// returns the error it gave, if any.
fn readAs(state: *State, which: u8, body: []const u8, clean: bool) Error!?dens.ParseError {
    switch (which) {
        0 => {
            const count = dens.parseDens(body, &state.listed_out) catch |err| return @as(?dens.ParseError, err);
            if (clean) for (state.listed_out[0..count], state.listed[0..count]) |have, want| if (!std.meta.eql(have, want)) return error.Mismatch;
        },
        1 => {
            const count = dens.parseOperations(body, &state.operations_out) catch |err| return @as(?dens.ParseError, err);
            if (clean) for (state.operations_out[0..count], state.operations[0..count]) |have, want| if (!std.meta.eql(have, want)) return error.Mismatch;
        },
        2 => {
            const want = state.den;
            dens.parseDen(body, &state.den) catch |err| return @as(?dens.ParseError, err);
            if (clean and !std.meta.eql(want, state.den)) return error.Mismatch;
        },
        else => {
            const want = state.operation;
            dens.parseOperation(body, &state.operation) catch |err| return @as(?dens.ParseError, err);
            if (clean and !std.meta.eql(want, state.operation)) return error.Mismatch;
        },
    }
    return null;
}

fn write(random: std.Random, state: *State, which: u8, counts: [2]u32, fault: ?Fault) Error![]const u8 {
    var w: W = .fixed(&state.body);
    const written = switch (which) {
        0 => writeDens(random, state, counts[0], fault, &w),
        1 => writeOperations(random, state, counts[1], fault, &w),
        2 => writeDen(random, &state.den, fault, &w),
        else => writeOperation(random, &state.operation, fault, &w),
    };
    written catch return error.Mismatch;
    return w.buffered();
}

fn step(random: std.Random, state: *State, counts: *Counts) Error!void {
    const full = random.uintLessThan(u8, 8) == 0;
    const sizes: [2]u32 = if (full) .{ dens.dens_max, dens.operations_max } else .{ random.uintAtMost(u32, 4), random.uintAtMost(u32, 6) };
    drawLists(random, state, dens.dens_max + 1, dens.operations_max + 1);
    drawDen(random, &state.den);
    drawOperation(random, &state.operation);
    const which = random.uintLessThan(u8, 4);
    const body = try write(random, state, which, sizes, null);
    if (try readAs(state, which, body, true) != null) return error.Mismatch;
    counts.clean += 1;
    if (full and which < 2) counts.full += 1;
    switch (random.uintLessThan(u8, 3)) {
        0 => {
            const fault = random.enumValue(Fault);
            const want = expected(fault, which) orelse return;
            var faulted = sizes;
            if (fault == .too_many) faulted = .{ dens.dens_max + 1, dens.operations_max + 1 };
            if (fault == .twice) faulted = .{ @max(faulted[0], 2), @max(faulted[1], 2) };
            if (which < 2 and faulted[which] == 0) faulted[which] = 1;
            if (which == 2 and fault == .date and state.den.reinforced_until == null) state.den.reinforced_until = 1_800_000_000;
            const broken = try write(random, state, which, faulted, if (fault == .too_many) null else fault);
            const got = try readAs(state, which, broken, false) orelse return error.Mismatch;
            if (got != want) return error.Mismatch;
            counts.faults[@backingInt(fault)] += 1;
        },
        1 => try checkBounded(state, which, body[0..random.uintLessThan(usize, body.len)]),
        else => {
            state.body[random.uintLessThan(usize, body.len)] = random.int(u8);
            try checkBounded(state, which, state.body[0..body.len]);
        },
    }
    counts.broken += 1;
}

pub fn run(seed: u64) Error!void {
    const static = struct {
        var state: State = .{};
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0xde_25);
    const random = prng.random();
    var counts: Counts = .{};
    const iterations = cc.constants.fuzz_iterations_max / 16;
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        try step(random, &static.state, &counts);
    }
    if (counts.clean == 0 or counts.broken == 0 or counts.full == 0) return error.LimitMissed;
    for (counts.faults) |fault| if (fault == 0) return error.LimitMissed;
    std.debug.print("fuzz mercenary dens: {d} iterations, {d} clean, {d} at the limit, {d} broken\n", .{ counts.iterations, counts.clean, counts.full, counts.broken });
}
