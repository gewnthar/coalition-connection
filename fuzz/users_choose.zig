//! Fuzz target for a choice on the characters page reading Postgres's reply
//! (`cc.users.choose.Choose`, driven through its `exchange`).
//!
//! Each iteration makes one job (a choice of main, a removal, a token's removal or a
//! label), starts it, and hands it a reply as the backend would frame it: ParseComplete,
//! BindComplete and the one text column's description, then up to three data rows, then
//! CommandComplete and ReadyForQuery; or a refusal (ErrorResponse with its SQLSTATE, after
//! no row or one good row) and ReadyForQuery. Each row is good or has one fault: a NULL,
//! empty, too long, edge-space or bad-byte name, a field length past the body or under -1,
//! a byte after the field, or a column count that isn't one.
//!
//! A model walks the rows in order: a framing fault ends the job with the wire's error; a
//! row after a good one ends it with `RowsTooMany`, whatever its name; else a name EVE
//! can't give ends it with `NameInvalid`. With no fault, the job ends well, chosen exactly
//! when one row came, with that row's name; a refusal ends it with `QueryRefused` and the
//! SQLSTATE sent. A failed job keeps the first row's name and nothing else.
//!
//! The run fails with `error.LimitMissed` unless every outcome came up, each kind of bad
//! name was refused, a second row was refused while its name was bad too, a refusal came
//! after a row, and the longest name was chosen. Every loop is bounded; a failing seed
//! replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const choose = cc.users.choose;
const wire = cc.pg.wire;

pub const Error = error{ Mismatch, LimitMissed };

const name_max: u32 = cc.users.name_size_max;
const rows_max: u32 = 3;
const name_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 '-.";
/// A data row: count, length word, one name past the limit, and a trailing byte.
const row_body_max: u32 = 2 + 4 + name_max + 1 + 1;
/// The type byte and length word ahead of a body.
const message_header: u32 = 5;
/// The statement written by `start`: the label's SQL is the longest, well under this.
const sent_size: u32 = 4096;

const RowKind = enum(u8) {
    good,
    name_null,
    name_empty,
    name_long,
    name_space,
    name_byte,
    length_past,
    length_under,
    trailing,
    columns,
};

const Outcome = enum(u8) {
    chosen,
    none,
    refused,
    rows_too_many,
    name_invalid,
    body_truncated,
    length_invalid,
    body_trailing,
    shape_invalid,
};

const outcome_count = std.enums.values(Outcome).len;
/// The name kinds after `good`, each counted when refused.
const bad_name_count = @backingInt(RowKind.name_byte) - @backingInt(RowKind.good);

const Counts = struct {
    iterations: u32 = 0,
    outcomes: [outcome_count]u32 = @splat(0),
    bad_names: [bad_name_count]u32 = @splat(0),
    second_over_bad_name: u32 = 0,
    refused_after_row: u32 = 0,
    longest_chosen: u32 = 0,
};

const Row = struct {
    kind: RowKind,
    name: [name_max + 1]u8 = undefined,
    len: u32 = 0,

    fn nameSlice(row: *const Row) []const u8 {
        assert(row.len <= name_max + 1);
        assert(row.kind != .name_null or row.len == 0);
        return row.name[0..row.len];
    }
};

const Script = struct {
    rows: [rows_max]Row = undefined,
    count: u32 = 0,
    refused: bool = false,
    sqlstate: [5]u8 = undefined,
};

fn drawKind(random: std.Random) RowKind {
    if (random.boolean()) return .good;
    const last = std.enums.values(RowKind).len - 1;
    return @fromBackingInt(@intCast(random.intRangeAtMost(u8, 1, last)));
}

/// A row of `kind`: a good name for the good and framing kinds, else a name with its fault.
fn drawRow(random: std.Random, kind: RowKind) Row {
    var row: Row = .{ .kind = kind };
    if (kind == .name_null or kind == .name_empty) return row;
    row.len = if (kind == .name_long) name_max + 1 else if (random.boolean()) name_max else random.intRangeAtMost(u32, 1, name_max);
    var index: u32 = 0;
    while (index < row.len) : (index += 1) {
        row.name[index] = name_alphabet[random.uintLessThan(u32, name_alphabet.len)];
    }
    if (row.name[0] == ' ') row.name[0] = 'A';
    if (row.name[row.len - 1] == ' ') row.name[row.len - 1] = 'z';
    if (kind == .name_space) row.name[if (random.boolean()) 0 else row.len - 1] = ' ';
    if (kind == .name_byte) {
        const byte = random.uintAtMost(u8, 0x20 + 0x80);
        // A control byte, DEL, or one with its top bit set.
        row.name[random.uintLessThan(u32, row.len)] = if (byte < 0x20) byte else if (byte == 0x20) 0x7f else byte - 0x21 + 0x80;
    }
    assert(row.len <= name_max + 1);
    return row;
}

fn drawScript(random: std.Random) Script {
    var script: Script = .{};
    script.refused = random.uintLessThan(u8, 6) == 0;
    script.count = if (script.refused) random.uintAtMost(u32, 1) else random.uintAtMost(u32, rows_max);
    var index: u32 = 0;
    while (index < script.count) : (index += 1) {
        const kind: RowKind = if (script.refused) .good else drawKind(random);
        script.rows[index] = drawRow(random, kind);
    }
    for (&script.sqlstate) |*byte| byte.* = '0' + random.uintLessThan(u8, 10);
    assert(script.count <= rows_max);
    return script;
}

/// The model: how the job must end for `script`.
fn model(script: *const Script) Outcome {
    assert(script.count <= rows_max);
    assert(!script.refused or script.count <= 1);
    for (script.rows[0..script.count], 0..) |*row, index| {
        switch (row.kind) {
            .length_past => return .body_truncated,
            .length_under => return .length_invalid,
            .trailing => return .body_trailing,
            .columns => return .shape_invalid,
            else => {},
        }
        // Every row before this one was good, so a name is already kept.
        if (index > 0) return .rows_too_many;
        if (row.kind != .good) return .name_invalid;
    }
    if (script.refused) return .refused;
    return if (script.count == 1) .chosen else .none;
}

fn drawJob(random: std.Random) choose.Choose {
    const user = random.intRangeAtMost(u64, 1, std.math.maxInt(i64));
    const character = random.intRangeAtMost(u64, 1, std.math.maxInt(i64));
    return switch (random.uintLessThan(u8, 4)) {
        0 => .init(.make_main, user, character),
        1 => .init(.remove, user, character),
        2 => .init(.remove_access, user, character),
        else => blk: {
            const label = cc.users.label.parse("Account 3") catch unreachable;
            break :blk .initLabel(user, character, &label);
        },
    };
}

/// A DataRow's body for `row`, with its fault if it has one in the framing.
fn rowBody(row: *const Row, buffer: *[row_body_max]u8) []const u8 {
    assert(row.len <= name_max + 1);
    const columns: i16 = if (row.kind == .columns) 2 else 1;
    std.mem.writeInt(i16, buffer[0..2], columns, .big);
    const length: i32 = switch (row.kind) {
        .name_null => -1,
        .length_past => @intCast(row.len + 1),
        .length_under => -2,
        else => @intCast(row.len),
    };
    std.mem.writeInt(i32, buffer[2..6], length, .big);
    @memcpy(buffer[6..][0..row.len], row.nameSlice());
    var size: u32 = 6 + row.len;
    if (row.kind == .trailing) {
        buffer[size] = 0;
        size += 1;
    }
    assert(size <= row_body_max);
    return buffer[0..size];
}

/// Frames `body` as a backend message, splits it off again and hands it to the job.
/// Returns null once the job failed.
fn feed(exchange: *const cc.pg.driver.Exchange, writer: *wire.Writer, kind: wire.Backend, body: []const u8) Error!?cc.pg.driver.Exchange.Step {
    assert(body.len <= row_body_max + 32);
    var bytes: [message_header + row_body_max + 32]u8 = undefined;
    bytes[0] = @backingInt(kind);
    std.mem.writeInt(i32, bytes[1..5], @intCast(body.len + 4), .big);
    @memcpy(bytes[message_header..][0..body.len], body);
    const length: u32 = message_header + @as(u32, @intCast(body.len));
    const frame = wire.decodeFrame(bytes[0..length]) catch return error.Mismatch;
    if (frame.kind != kind or frame.consumed != length) return error.Mismatch;
    return exchange.receive(exchange.context, frame, writer) catch return null;
}

/// Feeds a message no fault rides on: the job must still wait for more.
fn feedPending(exchange: *const cc.pg.driver.Exchange, writer: *wire.Writer, kind: wire.Backend, body: []const u8) Error!void {
    const got = try feed(exchange, writer, kind, body) orelse return error.Mismatch;
    if (got != .pending) return error.Mismatch;
}

const description = blk: {
    var body: [2 + 5 + 18]u8 = undefined;
    std.mem.writeInt(i16, body[0..2], 1, .big);
    @memcpy(body[2..7], "name\x00");
    std.mem.writeInt(i32, body[7..11], 0, .big); // Table OID.
    std.mem.writeInt(i16, body[11..13], 0, .big); // Column number.
    std.mem.writeInt(i32, body[13..17], @backingInt(cc.pg.query.Type.text), .big);
    std.mem.writeInt(i16, body[17..19], -1, .big); // Type size.
    std.mem.writeInt(i32, body[19..23], -1, .big); // Type modifier.
    std.mem.writeInt(i16, body[23..25], 1, .big); // Binary format.
    break :blk body;
};

/// Plays `script` to the job; returns whether the job failed before ReadyForQuery.
fn play(exchange: *const cc.pg.driver.Exchange, writer: *wire.Writer, script: *const Script) Error!bool {
    assert(script.count <= rows_max);
    try feedPending(exchange, writer, .parse_complete, "");
    try feedPending(exchange, writer, .bind_complete, "");
    try feedPending(exchange, writer, .row_description, &description);
    for (script.rows[0..script.count]) |*row| {
        var buffer: [row_body_max]u8 = undefined;
        const got = try feed(exchange, writer, .data_row, rowBody(row, &buffer)) orelse return true;
        if (got != .pending) return error.Mismatch;
    }
    if (script.refused) {
        var body: [16]u8 = undefined;
        body[0..8].* = "SERROR\x00C".*;
        body[8..13].* = script.sqlstate;
        body[13..16].* = "\x00\x00\x00".*;
        try feedPending(exchange, writer, .error_response, body[0..15]);
    } else {
        try feedPending(exchange, writer, .command_complete, "UPDATE 1\x00");
    }
    const end = try feed(exchange, writer, .ready_for_query, "I") orelse return error.Mismatch;
    if (end != .done or end.done != .idle) return error.Mismatch;
    return false;
}

fn wantError(outcome: Outcome) choose.Error {
    return switch (outcome) {
        .refused => error.QueryRefused,
        .rows_too_many => error.RowsTooMany,
        .name_invalid => error.NameInvalid,
        .body_truncated => error.BodyTruncated,
        .length_invalid => error.LengthInvalid,
        .body_trailing => error.BodyTrailing,
        .shape_invalid => error.ResultShapeInvalid,
        .chosen, .none => unreachable,
    };
}

/// Checks the job's end against the model's outcome.
fn check(job: *const choose.Choose, script: *const Script, want: Outcome, failed: bool) Error!void {
    assert(job.name_len <= name_max);
    const first_good = script.count > 0 and script.rows[0].kind == .good;
    // The first row's name is kept once taken, and no other.
    const kept: []const u8 = if (first_good) script.rows[0].nameSlice() else "";
    if (!std.mem.eql(u8, job.name[0..job.name_len], kept)) return error.Mismatch;
    if (want == .chosen or want == .none) {
        if (failed or !job.done or job.failure != null or job.sqlstate != null) return error.Mismatch;
        if (job.chosen() != (want == .chosen)) return error.Mismatch;
        if (want == .chosen and !std.mem.eql(u8, job.nameSlice(), kept)) return error.Mismatch;
        return;
    }
    const failure = job.failure orelse return error.Mismatch;
    if (failure != wantError(want)) return error.Mismatch;
    if (want == .refused) {
        if (failed or !job.done) return error.Mismatch;
        if (!std.mem.eql(u8, &(job.sqlstate orelse return error.Mismatch), &script.sqlstate)) return error.Mismatch;
    } else if (!failed or job.done or job.sqlstate != null) return error.Mismatch;
}

fn count(counts: *Counts, script: *const Script, want: Outcome) void {
    assert(script.count <= rows_max);
    counts.outcomes[@backingInt(want)] += 1;
    if (want == .name_invalid) counts.bad_names[@backingInt(script.rows[0].kind) - 1] += 1;
    if (want == .rows_too_many) {
        const second = script.rows[1].kind;
        if (second != .good and @backingInt(second) <= @backingInt(RowKind.name_byte)) counts.second_over_bad_name += 1;
    }
    if (want == .refused and script.count == 1) counts.refused_after_row += 1;
    if (want == .chosen and script.rows[0].len == name_max) counts.longest_chosen += 1;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    var job = drawJob(random);
    var sent: [sent_size]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const exchange = job.exchange();
    exchange.start(exchange.context, &writer) catch return error.Mismatch;
    if (writer.written().len == 0) return error.Mismatch;
    const script = drawScript(random);
    const want = model(&script);
    const failed = try play(&exchange, &writer, &script);
    try check(&job, &script, want, failed);
    count(counts, &script, want);
}

fn reachedAll(counts: *const Counts) bool {
    for (counts.outcomes) |seen| if (seen == 0) return false;
    for (counts.bad_names) |seen| if (seen == 0) return false;
    return counts.second_over_bad_name > 0 and counts.refused_after_row > 0 and counts.longest_chosen > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xc405_e000_c405_e000);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz users_choose: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz users_choose: seed={d} outcomes={any} bad names={any} second over bad name={d} " ++
        "refused after row={d} longest chosen={d}\n", .{
        seed,                        counts.outcomes,          counts.bad_names,
        counts.second_over_bad_name, counts.refused_after_row, counts.longest_chosen,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
