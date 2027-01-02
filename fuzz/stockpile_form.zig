//! Fuzz target for the stockpiles' form (`cc.live.stockpiles_page.parseForm`).
//!
//! Each iteration draws one of the form's actions and its fields from a model that knows
//! what the parser must give: a name with escapes and padding, a place or anywhere, alerts
//! on or off, every character or a list of them, a thing's type, wanted amount and lower
//! level, a pasted text, a list, or things as `type-amount.` entries. The action comes first
//! or last, and a field the form doesn't name may stand anywhere. An iteration may carry
//! one fault: the action missing or unknown, the stockpile's ID missing or zero, a name
//! empty, too long or holding a control byte, an amount of zero or past the limit, a type
//! past int4, a lower level at what is wanted, a choice that isn't one, a character's ID
//! that isn't one, too many characters or none ticked, a bad escape in the paste, a list's
//! ID of zero, or things that aren't things; each must be refused with its own error. A
//! form read whole is checked field by field against the model. Then the body is cut or
//! has bytes changed at random: the parser must give an error or a form inside every bound.
//!
//! The run fails with `error.LimitMissed` unless every action was read and every fault
//! refused, and a name at its size limit and the most characters were read. Every loop is
//! bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");
const page = cc.live.stockpiles_page;
const sp = cc.users.stockpiles_page;
const shopping = cc.users.shopping;

const Do = page.Do;
const Form = page.Form;
const name_max = sp.name_size_max;
const characters_max = sp.characters_max;
const body_max = cc.constants.http_request_size_max;
const paste_max: u32 = 600;
const things_max: u32 = 40;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { none, no_do, bad_do, no_pile, zero_pile, empty_name, long_name, control_name, zero_amount, over_amount, big_type, low_at_wanted, bad_choice, bad_character, many_characters, no_characters, bad_escape, zero_list, bad_things };

const Body = struct {
    bytes: [body_max]u8 = undefined,
    len: u32 = 0,

    fn put(b: *Body, text: []const u8) void {
        assert(b.len + text.len <= body_max);
        @memcpy(b.bytes[b.len..][0..text.len], text);
        b.len += @intCast(text.len);
    }

    fn print(b: *Body, comptime format: []const u8, args: anytype) void {
        const printed = std.fmt.bufPrint(b.bytes[b.len..], format, args) catch unreachable;
        b.len += @intCast(printed.len);
        assert(b.len <= body_max);
    }

    fn field(b: *Body, comptime format: []const u8, args: anytype) void {
        if (b.len > 0) b.put("&");
        b.print(format, args);
    }
};

const Counts = struct {
    iterations: u32 = 0,
    read: [@typeInfo(Do).@"enum".field_names.len]u32 = @splat(0),
    refused: [@typeInfo(Fault).@"enum".field_names.len]u32 = @splat(0),
    cut: u32 = 0,
    longest_name: u32 = 0,
    most_characters: u32 = 0,
};

/// What the model expects of a form read whole.
const Expect = struct {
    fault: Fault = .none,
    form: Form = .{ .do = .make },
    name: [name_max]u8 = undefined,
    ids: [sp.ids_size_max]u8 = undefined,
    paste: [paste_max]u8 = undefined,
    paste_len: u32 = 0,
};

/// The faults that `do` can carry, beside the action's own.
fn faultFits(do: Do, fault: Fault) bool {
    return switch (fault) {
        .none, .no_do, .bad_do => true,
        .no_pile, .zero_pile => do != .make and do != .pick,
        .empty_name, .long_name, .control_name => do == .make or do == .rename,
        .zero_amount, .over_amount, .big_type => do == .thing or do == .one,
        .low_at_wanted => do == .thing,
        .bad_choice => do == .alerts or do == .characters,
        .bad_character, .many_characters, .no_characters => do == .characters,
        .bad_escape => do == .paste,
        .zero_list => do == .from_list or do == .to_list,
        .bad_things => do == .pick or do == .add,
    };
}

fn writeName(random: std.Random, body: *Body, e: *Expect) void {
    const f = &e.form;
    const len: u32 = switch (e.fault) {
        .empty_name => 0,
        .long_name => name_max + 1,
        else => if (random.uintLessThan(u8, 8) == 0) name_max else 1 + random.uintLessThan(u32, name_max),
    };
    body.field("name=", .{});
    if (random.boolean()) body.put("%20");
    for (0..len) |at| {
        const letter: u8 = if (e.fault == .control_name and at == len / 2) 0x01 else if (at > 0 and at + 1 < len and random.uintLessThan(u8, 6) == 0) ' ' else 'a' + random.uintLessThan(u8, 26);
        if (letter < 'a' or random.uintLessThan(u8, 4) == 0) body.print("%{X:0>2}", .{letter}) else body.put(&.{letter});
        if (at < name_max) e.name[at] = letter;
    }
    f.name_len = @intCast(@min(len, name_max));
    assert(f.name_len <= name_max);
}

fn writeCharacters(random: std.Random, body: *Body, e: *Expect) void {
    const f = &e.form;
    f.every = random.boolean() and e.fault != .no_characters;
    if (e.fault == .bad_choice) body.field("every=maybe", .{}) else body.field("every={s}", .{if (f.every) "yes" else "no"});
    const count: u32 = switch (e.fault) {
        .no_characters => 0,
        .many_characters => characters_max + 1,
        else => if (random.uintLessThan(u8, 16) == 0) characters_max else 1 + random.uintLessThan(u32, 6),
    };
    for (0..count) |at| {
        const id: u64 = if (e.fault == .bad_character and at + 1 == count) 0 else 90_000_000 + random.uintLessThan(u64, 1 << 40);
        if (id == 0) body.field("c=0{d}", .{at}) else body.field("c={d}", .{id});
        if (at > 0 and f.ids_len < e.ids.len) {
            e.ids[f.ids_len] = ',';
            f.ids_len += 1;
        }
        if (f.ids_len + 20 <= e.ids.len) f.ids_len += @intCast((std.fmt.bufPrint(e.ids[f.ids_len..], "{d}", .{id}) catch unreachable).len);
    }
    assert(count <= characters_max + 1);
}

fn writeThing(random: std.Random, body: *Body, e: *Expect) void {
    const f = &e.form;
    f.type_id = 1 + random.uintLessThan(u32, shopping.type_id_max);
    if (e.fault == .big_type) body.field("type={d}", .{@as(u64, shopping.type_id_max) + 1}) else body.field("type={d}", .{f.type_id});
    if (f.do == .remove) return;
    f.wanted = if (random.uintLessThan(u8, 8) == 0) sp.quantity_max else 2 + random.uintLessThan(u64, 10_000);
    switch (e.fault) {
        .zero_amount => body.field("wanted=0", .{}),
        .over_amount => body.field("wanted={d}", .{sp.quantity_max + 1}),
        else => body.field("wanted={d}", .{f.wanted}),
    }
    if (f.do == .one) {
        f.wants[0] = .{ .type_id = f.type_id, .quantity = f.wanted };
        f.wants_count = 1;
        return;
    }
    switch (if (e.fault == .low_at_wanted) 3 else random.uintLessThan(u8, 3)) {
        0 => {},
        1 => body.field("low=", .{}),
        2 => {
            f.low = 1 + random.uintLessThan(u64, f.wanted - 1);
            body.field("low={d}", .{f.low.?});
        },
        else => body.field("low={d}", .{f.wanted}),
    }
}

fn writePaste(random: std.Random, body: *Body, e: *Expect) void {
    e.paste_len = random.uintLessThan(u32, paste_max);
    body.field("paste=", .{});
    for (e.paste[0..e.paste_len]) |*byte| {
        byte.* = switch (random.uintLessThan(u8, 8)) {
            0 => '\n',
            1 => '\t',
            2 => ' ',
            else => '0' + random.uintLessThan(u8, 75),
        };
        if (std.ascii.isAlphanumeric(byte.*)) body.put(&.{byte.*}) else body.print("%{X:0>2}", .{byte.*});
    }
    if (e.fault == .bad_escape) body.put("%G1");
}

fn writeThings(random: std.Random, body: *Body, e: *Expect) void {
    const f = &e.form;
    body.field("things=", .{});
    if (e.fault == .bad_things) return body.put(if (random.boolean()) "" else "12x3.");
    f.wants_count = 1 + random.uintLessThan(u16, things_max);
    for (f.wants[0..f.wants_count]) |*want| {
        want.* = .{ .type_id = 1 + random.uintLessThan(u32, 100_000), .quantity = 1 + random.uintLessThan(u64, 1_000_000) };
        body.print("{d}-{d}.", .{ want.type_id, want.quantity });
    }
}

/// Writes the fields `e.form.do` names, with `e.fault`, as the model expects them.
fn writeFields(random: std.Random, body: *Body, e: *Expect) void {
    const f = &e.form;
    if (f.do != .make and f.do != .pick) switch (e.fault) {
        .no_pile => {},
        .zero_pile => body.field("pile=0", .{}),
        else => {
            f.pile = 1 + random.uintLessThan(u64, 1 << 50);
            body.field("pile={d}", .{f.pile});
        },
    };
    switch (f.do) {
        .make, .rename => writeName(random, body, e),
        .delete => {},
        .place => if (random.boolean()) {
            f.place = 30_000_000 + random.uintLessThan(u64, 1 << 30);
            body.field("place={d}", .{f.place.?});
        } else if (random.boolean()) body.field("place=", .{}),
        .alerts => {
            f.on = random.boolean();
            if (e.fault == .bad_choice) body.field("alerts=yes", .{}) else body.field("alerts={s}", .{if (f.on) "on" else "off"});
        },
        .characters => writeCharacters(random, body, e),
        .thing, .remove, .one => writeThing(random, body, e),
        .paste => writePaste(random, body, e),
        .from_list, .to_list => if (e.fault == .zero_list) body.field("list=0", .{}) else {
            f.list = 1 + random.uintLessThan(u64, 1 << 40);
            body.field("list={d}", .{f.list});
        },
        .pick, .add => writeThings(random, body, e),
    }
}

/// The error `fault` must give.
fn refusalOf(fault: Fault) page.FormError {
    assert(fault != .none);
    return switch (fault) {
        .none => unreachable,
        .no_do, .no_pile => error.FieldInvalid,
        .bad_do, .bad_choice => error.ChoiceInvalid,
        .zero_pile, .zero_list => error.IdInvalid,
        .empty_name, .long_name, .control_name => error.NameInvalid,
        .zero_amount, .over_amount, .big_type, .low_at_wanted => error.AmountInvalid,
        .bad_character, .many_characters, .no_characters => error.CharactersInvalid,
        .bad_escape => error.FieldInvalid,
        .bad_things => error.ThingsInvalid,
    };
}

fn checkRead(got: *const Form, paste: []const u8, e: *const Expect) Error!void {
    const f = &e.form;
    assert(e.fault == .none);
    assert(got.do == f.do);
    const same = got.pile == f.pile and got.list == f.list and got.type_id == f.type_id and got.wanted == f.wanted and
        std.meta.eql(got.low, f.low) and std.meta.eql(got.place, f.place) and got.on == f.on and got.every == f.every and
        got.wants_count == f.wants_count and std.mem.eql(u8, got.ids[0..got.ids_len], e.ids[0..f.ids_len]) and
        std.mem.eql(u8, paste, e.paste[0..e.paste_len]);
    if (!same) return error.Mismatch;
    for (got.wants[0..got.wants_count], f.wants[0..f.wants_count]) |a, b| if (!std.meta.eql(a, b)) return error.Mismatch;
    if (f.do == .make or f.do == .rename) {
        const name = std.mem.trim(u8, e.name[0..f.name_len], " ");
        if (!std.mem.eql(u8, got.nameSlice(), name)) return error.Mismatch;
    }
}

/// A form read from a changed body still keeps every bound.
fn checkBounds(got: *const Form) Error!void {
    if (got.do != .make and got.do != .pick and got.pile == 0) return error.Mismatch;
    if (got.name_len > name_max or got.ids_len > sp.ids_size_max) return error.Mismatch;
    if (got.wants_count > sp.adds_max or got.paste.len > sp.paste_size_max) return error.Mismatch;
    if (got.low) |low| if (low >= got.wanted) return error.Mismatch;
    _ = got.action();
}

fn step(random: std.Random, counts: *Counts) Error!void {
    const static = struct {
        var expect: Expect = .{};
        var got: Form = .{ .do = .make };
        var paste: [sp.paste_size_max]u8 = undefined;
    };
    const body = &body_store;
    const e = &static.expect;
    body.len = 0;
    const do = random.enumValue(Do);
    var fault: Fault = if (random.uintLessThan(u8, 3) == 0) random.enumValue(Fault) else .none;
    if (!faultFits(do, fault)) fault = .none;
    e.* = .{ .fault = fault, .form = .{ .do = do } };
    const do_last = random.boolean();
    if (!do_last) writeDo(body, do, fault);
    if (random.uintLessThan(u8, 4) == 0) body.field("z=1", .{});
    writeFields(random, body, e);
    if (do_last) writeDo(body, do, fault);
    page.parseForm(body.bytes[0..body.len], &static.paste, &static.got) catch |err| {
        if (fault == .none or err != refusalOf(fault)) {
            std.debug.print("fuzz stockpile_form: {t} with fault {t} gave {t}\n", .{ do, fault, err });
            return error.Mismatch;
        }
        counts.refused[@backingInt(fault)] += 1;
        return cut(random, counts);
    };
    if (fault != .none) return error.Mismatch;
    try checkRead(&static.got, static.got.paste, e);
    counts.read[@backingInt(do)] += 1;
    if (do == .make or do == .rename) counts.longest_name = @max(counts.longest_name, static.got.name_len);
    if (do == .characters) counts.most_characters = @max(counts.most_characters, @as(u32, @intCast(std.mem.count(u8, static.got.ids[0..static.got.ids_len], ","))) + 1);
    try cut(random, counts);
}

fn writeDo(body: *Body, do: Do, fault: Fault) void {
    switch (fault) {
        .no_do => {},
        .bad_do => body.field("do=makes", .{}),
        else => body.field("do={t}", .{do}),
    }
}

/// Cuts the body or changes some of its bytes, and parses it again.
fn cut(random: std.Random, counts: *Counts) Error!void {
    const static = struct {
        var got: Form = .{ .do = .make };
        var paste: [sp.paste_size_max]u8 = undefined;
    };
    const body = &body_store;
    assert(body.len <= body_max);
    const bytes = body.bytes[0..random.uintAtMost(u32, body.len)];
    var changes: u8 = random.uintLessThan(u8, 4);
    while (changes > 0 and bytes.len > 0) : (changes -= 1) bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8);
    page.parseForm(bytes, &static.paste, &static.got) catch return;
    try checkBounds(&static.got);
    counts.cut += 1;
}

var body_store: Body = .{};

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x5709_f0f0_5709_f0f0);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz stockpile_form: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    std.debug.print("fuzz stockpile_form: seed={d} read={any} refused={any} cut={d} longest name={d} most characters={d}\n", .{
        seed, counts.read, counts.refused[1..], counts.cut, counts.longest_name, counts.most_characters,
    });
    for (counts.read) |count| if (count == 0) return error.LimitMissed;
    for (counts.refused[1..]) |count| if (count == 0) return error.LimitMissed;
    if (counts.longest_name != name_max or counts.most_characters != characters_max) return error.LimitMissed;
}
