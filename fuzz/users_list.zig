//! Fuzz target for reading a row of a user's character list back from Postgres
//! (`cc.users.decodeListed`).
//!
//! Each iteration draws the row's four fields as `query.Row.field` would hand them over
//! and checks the answer against a model that knows the rules from the doc comments: the
//! ID is exactly eight bytes, a big-endian int8 above zero; the name is 1 to
//! `sso_character_name_size_max` bytes of printable ASCII, a space allowed but not first or
//! last; the main flag is exactly one byte, 0 or 1; the label is NULL (none) or 1 to
//! `character_label_code_points_max` code points with no space at an end and no control
//! character; and the fields are checked in that order. Labels are drawn from ASCII, so
//! the model counts code points as bytes; the label module's own tests cover the rest of
//! Unicode. The model reads the integer with its own shifts, never with the parser's call.
//! Fields come as:
//!
//!   - an ID: null, eight bytes near 0, 1, the largest int8 or negative, anywhere, or a
//!     field of another length;
//!   - a name: null, a valid one at any length up to one past the limit, one with a space
//!     at an end, one with a byte swapped for any byte value, or random bytes;
//!   - a flag: null, 0 or 1, any one byte, or a field of another length;
//!   - a label: null, a valid one at any length up to one past the limit, an empty one,
//!     one with a space at an end, or one with a byte swapped for a control byte.
//!
//! The run fails with `error.LimitMissed` unless it reached a main and an alt accepted, the
//! largest ID and longest name accepted, and each refusal: a null, short, zero and negative
//! ID; a null, empty, too long, edge-space and bad-byte name; a null, wrong-length and
//! wrong-value flag; a label kept, at its longest, and none; an empty, too long,
//! edge-space and control-byte label; and a row refused for its ID while its name was bad
//! too, for its name while its flag was bad too, and for its flag while its label was bad
//! too. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const users = cc.users;

pub const Error = error{ Mismatch, LimitMissed };

const name_max: u32 = cc.constants.sso_character_name_size_max;
/// Names run one byte past the limit, so the length bound is crossed.
const field_max: u32 = name_max + 1;
const name_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 '-.";
const label_max: u32 = cc.constants.character_label_code_points_max;
const label_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 &<>\"'#~";

comptime {
    // drawId writes eight bytes and draws lengths up to nine.
    assert(field_max >= 9);
}

const Counts = struct {
    iterations: u32 = 0,
    mains: u32 = 0,
    alts: u32 = 0,
    largest_id: u32 = 0,
    longest_name: u32 = 0,
    id_null: u32 = 0,
    id_length: u32 = 0,
    id_zero: u32 = 0,
    id_negative: u32 = 0,
    name_null: u32 = 0,
    name_empty: u32 = 0,
    name_long: u32 = 0,
    name_space: u32 = 0,
    name_byte: u32 = 0,
    flag_null: u32 = 0,
    flag_length: u32 = 0,
    flag_value: u32 = 0,
    label_kept: u32 = 0,
    label_longest: u32 = 0,
    label_none: u32 = 0,
    label_empty: u32 = 0,
    label_long: u32 = 0,
    label_space: u32 = 0,
    label_control: u32 = 0,
    id_over_name: u32 = 0,
    name_over_flag: u32 = 0,
    flag_over_label: u32 = 0,
};

/// A label field: ASCII, up to one byte past the limit.
const LabelField = struct {
    bytes: [label_max + 1]u8 = undefined,
    len: u32 = 0,
    present: bool = true,

    fn slice(field: *const LabelField) ?[]const u8 {
        assert(field.len <= label_max + 1);
        assert(field.present or field.len == 0);
        return if (field.present) field.bytes[0..field.len] else null;
    }
};

/// Whether the model takes `field` as a label (null is no label, and taken).
fn modelLabel(field: ?[]const u8) bool {
    const bytes = field orelse return true;
    if (bytes.len == 0 or bytes.len > label_max) return false;
    if (bytes[0] == ' ' or bytes[bytes.len - 1] == ' ') return false;
    for (bytes) |byte| {
        if (byte < ' ' or byte > '~') return false;
    }
    return true;
}

fn drawLabel(random: std.Random, field: *LabelField) void {
    assert(field.len == 0);
    const choice = random.uintLessThan(u8, 6);
    if (choice == 0) {
        field.present = false;
        return;
    }
    field.len = if (random.boolean()) random.uintAtMost(u32, label_max + 1) else label_max;
    if (choice == 1) field.len = 0;
    var index: u32 = 0;
    while (index < field.len) : (index += 1) {
        field.bytes[index] = label_alphabet[random.uintLessThan(u32, label_alphabet.len)];
    }
    if (field.len == 0) return;
    if (choice == 3) {
        const control = random.uintAtMost(u8, 0x20);
        field.bytes[random.uintLessThan(u32, field.len)] = if (control == 0x20) 0x7f else control;
    }
    if (choice == 4) field.bytes[if (random.boolean()) 0 else field.len - 1] = ' ';
    assert(field.len <= label_max + 1);
}

fn countLabel(counts: *Counts, label: ?[]const u8) void {
    assert(!modelLabel(label));
    const bytes = label.?; // NULL is always taken.
    if (bytes.len == 0) {
        counts.label_empty += 1;
    } else if (bytes.len > label_max) {
        counts.label_long += 1;
    } else if (bytes[0] == ' ' or bytes[bytes.len - 1] == ' ') {
        counts.label_space += 1;
    } else counts.label_control += 1;
}

const Field = struct {
    bytes: [field_max]u8 = undefined,
    len: u32 = 0,
    present: bool = true,

    fn slice(field: *const Field) ?[]const u8 {
        assert(field.len <= field_max);
        assert(field.present or field.len == 0);
        return if (field.present) field.bytes[0..field.len] else null;
    }
};

/// The ID the model reads from `field`, or null when the row must be refused for it.
fn modelId(field: ?[]const u8) ?u64 {
    const bytes = field orelse return null;
    if (bytes.len != 8) return null;
    var value: u64 = 0;
    for (bytes) |byte| value = (value << 8) | byte;
    // The top bit is int8's sign: a negative value, or zero, is no character.
    if (value == 0 or (value >> 63) != 0) return null;
    return value;
}

/// Whether the model takes `field` as a name.
fn modelName(field: ?[]const u8) bool {
    const bytes = field orelse return false;
    if (bytes.len == 0 or bytes.len > name_max) return false;
    if (bytes[0] == ' ' or bytes[bytes.len - 1] == ' ') return false;
    for (bytes) |byte| {
        if (byte < ' ' or byte > '~') return false;
    }
    return true;
}

/// The flag the model reads from `field`, or null when the row must be refused for it.
fn modelFlag(field: ?[]const u8) ?bool {
    const bytes = field orelse return null;
    if (bytes.len != 1 or bytes[0] > 1) return null;
    return bytes[0] == 1;
}

fn drawId(random: std.Random, field: *Field) void {
    assert(field.len == 0);
    const choice = random.uintLessThan(u8, 6);
    if (choice == 0) {
        field.present = false;
        return;
    }
    const value: u64 = switch (choice) {
        1 => random.uintAtMost(u64, 2),
        2 => std.math.maxInt(i64) - random.uintAtMost(u64, 1),
        3 => (@as(u64, 1) << 63) | random.int(u64),
        else => random.int(u64),
    };
    std.mem.writeInt(u64, field.bytes[0..8], value, .big);
    // Now and then a field of another length: cut short or one byte long.
    field.len = if (random.uintLessThan(u8, 8) == 0) random.uintAtMost(u32, 9) else 8;
    assert(field.len <= 9);
}

fn drawName(random: std.Random, field: *Field) void {
    assert(field.len == 0);
    const choice = random.uintLessThan(u8, 6);
    if (choice == 0) {
        field.present = false;
        return;
    }
    field.len = if (random.boolean()) random.uintAtMost(u32, field_max) else name_max;
    var index: u32 = 0;
    while (index < field.len) : (index += 1) {
        field.bytes[index] = if (choice == 5) random.int(u8) else name_alphabet[random.uintLessThan(u32, name_alphabet.len)];
    }
    if (field.len == 0) return;
    if (choice == 3) field.bytes[random.uintLessThan(u32, field.len)] = random.int(u8);
    if (choice == 4) field.bytes[if (random.boolean()) 0 else field.len - 1] = ' ';
    assert(field.len <= field_max);
}

fn drawFlag(random: std.Random, field: *Field) void {
    assert(field.len == 0);
    switch (random.uintLessThan(u8, 6)) {
        0 => field.present = false,
        1, 2, 3 => {
            field.bytes[0] = random.uintAtMost(u8, 1);
            field.len = 1;
        },
        4 => {
            field.bytes[0] = random.int(u8);
            field.len = 1;
        },
        else => {
            field.len = random.uintAtMost(u32, 3);
            @memset(field.bytes[0..field.len], random.uintAtMost(u8, 1));
        },
    }
    assert(field.len <= 3);
}

fn countName(counts: *Counts, name: ?[]const u8) void {
    assert(!modelName(name));
    const bytes = name orelse {
        counts.name_null += 1;
        return;
    };
    if (bytes.len == 0) {
        counts.name_empty += 1;
    } else if (bytes.len > name_max) {
        counts.name_long += 1;
    } else if (bytes[0] == ' ' or bytes[bytes.len - 1] == ' ') {
        counts.name_space += 1;
    } else counts.name_byte += 1;
}

fn countRefusal(counts: *Counts, id: ?[]const u8, name: ?[]const u8, flag: ?[]const u8, label: ?[]const u8) void {
    const id_bad = modelId(id) == null;
    const name_bad = !modelName(name);
    const flag_bad = modelFlag(flag) == null;
    const label_bad = !modelLabel(label);
    // Only a refused row is counted, and a row is refused for at least one field.
    assert(id_bad or name_bad or flag_bad or label_bad);
    if (label_bad) countLabel(counts, label);
    if (!id_bad and !name_bad and flag_bad and label_bad) counts.flag_over_label += 1;
    if (id == null) counts.id_null += 1 else if (id.?.len != 8) counts.id_length += 1 else if (id_bad) {
        if (std.mem.readInt(i64, id.?[0..8], .big) == 0) counts.id_zero += 1 else counts.id_negative += 1;
    }
    if (name_bad) countName(counts, name);
    if (flag == null) counts.flag_null += 1 else if (flag.?.len != 1) counts.flag_length += 1 else if (flag_bad) counts.flag_value += 1;
    if (id_bad and name_bad) counts.id_over_name += 1;
    if (!id_bad and name_bad and flag_bad) counts.name_over_flag += 1;
}

/// The error the model expects for a refused row: the first bad field's.
fn wantError(id: ?u64, name: bool, flag: ?bool) users.Error {
    const result: users.Error = if (id == null)
        error.CharacterIdInvalid
    else if (!name)
        error.NameInvalid
    else if (flag == null)
        error.MainFlagInvalid
    else
        error.LabelInvalid;
    assert(id == null or result != error.CharacterIdInvalid);
    assert(name or id == null or result == error.NameInvalid);
    return result;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    var id: Field = .{};
    var name: Field = .{};
    var flag: Field = .{};
    var label: LabelField = .{};
    drawId(random, &id);
    drawName(random, &name);
    drawFlag(random, &flag);
    drawLabel(random, &label);
    const want_id = modelId(id.slice());
    const want_name = modelName(name.slice());
    const want_flag = modelFlag(flag.slice());
    const want_label = modelLabel(label.slice());
    const got = users.decodeListed(id.slice(), name.slice(), flag.slice(), label.slice()) catch |err| {
        if (want_id != null and want_name and want_flag != null and want_label) return error.Mismatch;
        if (err != wantError(want_id, want_name, want_flag)) return error.Mismatch;
        countRefusal(counts, id.slice(), name.slice(), flag.slice(), label.slice());
        return;
    };
    if (want_id == null or !want_name or want_flag == null or !want_label) return error.Mismatch;
    if (got.id != want_id.? or got.main != want_flag.?) return error.Mismatch;
    if (!std.mem.eql(u8, got.nameSlice(), name.slice().?)) return error.Mismatch;
    if (!std.mem.eql(u8, got.label.slice(), label.slice() orelse "")) return error.Mismatch;
    if (label.slice() == null) counts.label_none += 1 else counts.label_kept += 1;
    if (label.len == label_max) counts.label_longest += 1;
    if (got.main) counts.mains += 1 else counts.alts += 1;
    if (got.id == std.math.maxInt(i64)) counts.largest_id += 1;
    if (name.len == name_max) counts.longest_name += 1;
}

fn reachedAll(counts: *const Counts) bool {
    return counts.mains > 0 and counts.alts > 0 and counts.largest_id > 0 and counts.longest_name > 0 and
        counts.id_null > 0 and counts.id_length > 0 and counts.id_zero > 0 and counts.id_negative > 0 and
        counts.name_null > 0 and counts.name_empty > 0 and counts.name_long > 0 and counts.name_space > 0 and
        counts.name_byte > 0 and counts.flag_null > 0 and counts.flag_length > 0 and counts.flag_value > 0 and
        counts.label_kept > 0 and counts.label_longest > 0 and counts.label_none > 0 and counts.label_empty > 0 and
        counts.label_long > 0 and counts.label_space > 0 and counts.label_control > 0 and
        counts.id_over_name > 0 and counts.name_over_flag > 0 and counts.flag_over_label > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x115e_d000_115e_d000);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz users_list: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz users_list: seed={d} mains={d} alts={d} largest id={d} longest name={d} " ++
        "id null={d} length={d} zero={d} negative={d} name null={d} empty={d} long={d} space={d} byte={d} " ++
        "flag null={d} length={d} value={d} label kept={d} longest={d} none={d} empty={d} long={d} space={d} " ++
        "control={d} id over name={d} name over flag={d} flag over label={d}\n", .{
        seed,                  counts.mains,           counts.alts,        counts.largest_id,    counts.longest_name,
        counts.id_null,        counts.id_length,       counts.id_zero,     counts.id_negative,   counts.name_null,
        counts.name_empty,     counts.name_long,       counts.name_space,  counts.name_byte,     counts.flag_null,
        counts.flag_length,    counts.flag_value,      counts.label_kept,  counts.label_longest, counts.label_none,
        counts.label_empty,    counts.label_long,      counts.label_space, counts.label_control, counts.id_over_name,
        counts.name_over_flag, counts.flag_over_label,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
