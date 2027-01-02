//! Fuzz target for the fleet readers (`cc.esi.fleet`): GET /characters/{character_id}/fleet
//! and GET /fleets/{fleet_id}/members.
//!
//! Each iteration draws a fleet and a members' list from a model: up to the limit of
//! members, with the fields the readers skip (role, ship, system, squad, wing, join time,
//! an unknown member) in any order. Written clean, each reader must give back exactly the
//! model. Then each is broken one way: a named fault (a member past the limit, a member
//! given twice, an ID out of range, a required field missing) must give its named error,
//! and a cut at any byte or one byte changed must give an error or a result inside every
//! bound.
//!
//! The run fails with `error.LimitMissed` unless answers were read clean, a list at the
//! limit among them, and each named fault came up. Every loop is bounded; a failing seed
//! replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const fleet = cc.esi.fleet;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { too_many, twice, id, missing };
const fault_count = std.enums.values(Fault).len;

/// The longest member written: every skipped field, at its longest.
const member_size_max: u32 = 320;
const body_size_max: u32 = (fleet.members_max + 1) * member_size_max + 2;
const iterations: u32 = 200;

const Static = struct {
    var body: [body_size_max]u8 = undefined;
    var model: [fleet.members_max + 1]u32 = undefined;
    var out: [fleet.members_max]u32 = undefined;
};

const Counts = struct {
    clean: u32 = 0,
    at_limit: u32 = 0,
    faults: [fault_count]u32 = @splat(0),
    refused: u32 = 0,
    taken: u32 = 0,
};

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xf1ee7);
    const random = prng.random();
    var counts: Counts = .{};
    for (0..iterations) |iteration| {
        try stepFleet(random, &counts);
        try stepMembers(random, &counts, iteration);
    }
    assert(counts.clean >= iterations);
    if (counts.at_limit == 0 or counts.refused == 0 or counts.taken == 0) return error.LimitMissed;
    for (counts.faults) |seen| if (seen == 0) return error.LimitMissed;
}

fn stepFleet(random: std.Random, counts: *Counts) Error!void {
    const fleet_id = random.intRangeAtMost(u64, 1, fleet.fleet_id_max);
    const boss = random.intRangeAtMost(u32, 1, fleet.id_max);
    var writer: std.Io.Writer = .fixed(&Static.body);
    const boss_first = random.boolean();
    writer.writeByte('{') catch unreachable;
    if (boss_first) writer.print("\"fleet_boss_id\":{d},", .{boss}) catch unreachable;
    writer.print("\"fleet_id\":{d},\"role\":\"fleet_commander\",\"squad_id\":-1,\"wing_id\":-1", .{fleet_id}) catch unreachable;
    if (!boss_first) writer.print(",\"fleet_boss_id\":{d}", .{boss}) catch unreachable;
    writer.writeByte('}') catch unreachable;
    const body = writer.buffered();
    const got = fleet.parseFleet(body) catch return error.Mismatch;
    if (got.fleet_id != fleet_id or got.boss_id != boss) return error.Mismatch;
    counts.clean += 1;
    try breakAnswer(random, body, counts, true);
}

fn stepMembers(random: std.Random, counts: *Counts, iteration: usize) Error!void {
    const at_limit = iteration % 50 == 7;
    const count: u32 = if (at_limit) fleet.members_max else random.uintAtMost(u32, 40);
    for (Static.model[0..count], 0..) |*id, index| {
        // Distinct by construction: a drawn high part above the index.
        id.* = @intCast(index + 1 + random.uintLessThan(u32, 1_000) * (fleet.members_max + 1));
    }
    const body = writeMembers(random, count);
    const read = fleet.parseMembers(body, &Static.out) catch return error.Mismatch;
    if (read != count or !std.mem.eql(u32, Static.out[0..count], Static.model[0..count])) return error.Mismatch;
    counts.clean += 1;
    counts.at_limit += @intFromBool(count == fleet.members_max);
    try breakAnswer(random, body, counts, false);
    if (count == 0) return;
    const drawn: Fault = @fromBackingInt(random.uintLessThan(u8, fault_count));
    // A member given twice needs two.
    const fault: Fault = if (drawn == .twice and count == 1) .id else drawn;
    const expected = faultOf(random, fault, count);
    const faulty = writeMembers(random, if (fault == .too_many) fleet.members_max + 1 else count);
    if (fleet.parseMembers(faulty, &Static.out)) |_| return error.Mismatch else |err| if (err != expected) return error.Mismatch;
    counts.faults[@backingInt(fault)] += 1;
}

/// Breaks the model one way and names the error it must give.
fn faultOf(random: std.Random, fault: Fault, count: u32) fleet.ParseError {
    assert(count >= 1 and count <= fleet.members_max);
    switch (fault) {
        .too_many => {
            for (Static.model[count .. fleet.members_max + 1], count..) |*id, index| id.* = @intCast(index + 1);
            return error.TooMany;
        },
        .twice => {
            assert(count >= 2);
            Static.model[count - 1] = Static.model[random.uintLessThan(u32, count - 1)];
            return error.Repeated;
        },
        .id => {
            Static.model[random.uintLessThan(u32, count)] = 0;
            return error.IdInvalid;
        },
        .missing => {
            Static.model[random.uintLessThan(u32, count)] = missing;
            return error.FieldInvalid;
        },
    }
}

/// A model value that writes a member with no character_id.
const missing: u32 = std.math.maxInt(u32);

fn writeMembers(random: std.Random, count: u32) []const u8 {
    assert(count <= fleet.members_max + 1);
    var writer: std.Io.Writer = .fixed(&Static.body);
    writer.writeByte('[') catch unreachable;
    for (Static.model[0..count], 0..) |id, index| {
        if (index > 0) writer.writeByte(',') catch unreachable;
        const before = writer.end;
        writer.writeByte('{') catch unreachable;
        if (id != missing) writer.print("\"character_id\":{d},", .{id}) catch unreachable;
        writer.writeAll("\"join_time\":\"2026-12-31T20:00:00Z\",\"role\":\"squad_member\",\"role_name\":\"Squad Member (Boss)\"," ++
            "\"ship_type_id\":587,\"solar_system_id\":30000142,\"squad_id\":-1,\"takes_fleet_warp\":true,\"wing_id\":-1") catch unreachable;
        if (random.boolean()) writer.writeAll(",\"station_id\":60003760,\"unknown\":{\"a\":[1,2]}") catch unreachable;
        writer.writeByte('}') catch unreachable;
        assert(writer.end - before <= member_size_max);
    }
    writer.writeByte(']') catch unreachable;
    return writer.buffered();
}

/// A cut at a drawn byte, then one byte changed: each must give an error, or a result
/// inside every bound.
fn breakAnswer(random: std.Random, body: []const u8, counts: *Counts, is_fleet: bool) Error!void {
    assert(body.len >= 2 and body.len <= body_size_max);
    const cut = random.uintLessThan(usize, body.len);
    try readBroken(body[0..cut], counts, is_fleet);
    const saved = Static.body[cut];
    Static.body[cut] = random.int(u8);
    try readBroken(Static.body[0..body.len], counts, is_fleet);
    Static.body[cut] = saved;
}

fn readBroken(body: []const u8, counts: *Counts, is_fleet: bool) Error!void {
    if (is_fleet) {
        const got = fleet.parseFleet(body) catch {
            counts.refused += 1;
            return;
        };
        if (got.fleet_id == 0 or got.fleet_id > fleet.fleet_id_max or got.boss_id == 0 or got.boss_id > fleet.id_max) return error.Mismatch;
    } else {
        const read = fleet.parseMembers(body, &Static.out) catch {
            counts.refused += 1;
            return;
        };
        if (read > fleet.members_max) return error.Mismatch;
        for (Static.out[0..read]) |id| if (id == 0 or id > fleet.id_max) return error.Mismatch;
    }
    counts.taken += 1;
}
