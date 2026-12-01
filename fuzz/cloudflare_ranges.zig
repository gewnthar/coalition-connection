//! Fuzz target for the Cloudflare range lists (`cc.cloudflare_ranges.parseList`).
//!
//! Each iteration builds one list and checks the parser against a model written here from
//! the module's own description, with addresses held as integers rather than bytes. Lists
//! come four ways:
//!
//!   - model lists: lines drawn to hit every refusal (the other family, a prefix too wide,
//!     past the address's width or written with a leading zero, host bits set, a
//!     special-purpose block, a range inside or around an earlier one, a blank line, a line
//!     too long), each checked for the exact error and the line it names;
//!   - clean lists: ranges that the model accepts, up to one past `ranges_max`, which must
//!     parse to exactly the ranges written, in order, and render into an ipset that holds
//!     each of them once, in order;
//!   - clean lists mutated once (a byte changed, put in or taken out): whatever comes back
//!     must be a named error with an empty list, or ranges that each meet every rule;
//!   - lists one byte either side of `list_size_max`.
//!
//! The run fails with `error.LimitMissed` unless every `ParseError` came up, both
//! families parsed, a list of exactly `ranges_max` ranges parsed, one more was refused,
//! the size limit was hit, and mutated lists were both accepted and refused. Every loop is
//! bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const ranges = cc.cloudflare_ranges;
const Family = ranges.Family;
const ParseError = ranges.ParseError;

pub const Error = error{ Mismatch, LimitMissed };

/// A tenth of the shared count: a list holds up to 65 lines, each checked against those
/// before it.
const iterations: u32 = cc.constants.fuzz_iterations_max / 10;
const lines_max: u32 = ranges.ranges_max + 2;
/// The most zeros put before a prefix: enough to push the longest IPv6 line past the limit.
const prefix_zeros_max: u32 = 12;
/// The longest line written: an IPv6 address in full, "/", the zeros and three digits.
const line_written_max: u32 = 39 + 1 + prefix_zeros_max + 3;
/// Room for the most lines at their longest, each with its newline, and a byte inserted.
const text_cap: u32 = lines_max * (line_written_max + 1) + 1;
const errors_count: u32 = 11;

/// One special-purpose block, as an integer: the IPv4 ones in the low 32 bits.
const Block = struct { address: u128, prefix: u8 };

/// RFC 6890's blocks the module promises to refuse, written from its doc comment.
const reserved_ip4 = [_]Block{
    .{ .address = 0x0000_0000, .prefix = 8 },  .{ .address = 0x0a00_0000, .prefix = 8 },
    .{ .address = 0x6440_0000, .prefix = 10 }, .{ .address = 0x7f00_0000, .prefix = 8 },
    .{ .address = 0xa9fe_0000, .prefix = 16 }, .{ .address = 0xac10_0000, .prefix = 12 },
    .{ .address = 0xc0a8_0000, .prefix = 16 }, .{ .address = 0xc612_0000, .prefix = 15 },
    .{ .address = 0xe000_0000, .prefix = 4 },  .{ .address = 0xf000_0000, .prefix = 4 },
};
const reserved_ip6 = [_]Block{
    .{ .address = 0, .prefix = 8 },
    .{ .address = @as(u128, 0x0064_ff9b) << 96, .prefix = 96 },
    .{ .address = @as(u128, 0x2001) << 112, .prefix = 32 },
    .{ .address = @as(u128, 0x2002) << 112, .prefix = 16 },
    .{ .address = @as(u128, 0xfc00) << 112, .prefix = 7 },
    .{ .address = @as(u128, 0xfe80) << 112, .prefix = 10 },
    .{ .address = @as(u128, 0xff00) << 112, .prefix = 8 },
};

/// One line as written: where it sits in the text, and what the model needs to judge it.
const Line = struct {
    start: u32,
    len: u32,
    family: Family,
    address: u128,
    /// As written in decimal: may be past the address's width.
    prefix: u32,
    /// Zeros were written before the prefix's digits.
    prefix_zeros: bool,
};

const Mode = enum(u8) { model, clean, mutated, size };

const Case = struct {
    family: Family,
    mode: Mode,
    text: [text_cap]u8 = undefined,
    len: u32 = 0,
    lines: [lines_max]Line = undefined,
    line_count: u32 = 0,

    fn slice(case: *const Case) []const u8 {
        assert(case.len <= text_cap);
        return case.text[0..case.len];
    }

    fn lineText(case: *const Case, index: u32) []const u8 {
        assert(index < case.line_count);
        const line = case.lines[index];
        assert(line.start + line.len <= case.len);
        return case.text[line.start..][0..line.len];
    }

    fn append(case: *Case, piece: []const u8) void {
        assert(case.len + piece.len <= text_cap);
        @memcpy(case.text[case.len..][0..piece.len], piece);
        case.len += @intCast(piece.len);
    }
};

const Expected = struct {
    err: ?ParseError,
    line: u32,
    /// The lines the model accepted, in order.
    accepted: [ranges.ranges_max]u32 = undefined,
    accepted_count: u32 = 0,
};

const Counts = struct {
    iterations: u32 = 0,
    errors: [errors_count]u32 = @splat(0),
    parsed_ip4: u32 = 0,
    parsed_ip6: u32 = 0,
    parsed_full: u32 = 0,
    refused_count: u32 = 0,
    refused_size: u32 = 0,
    mutated_accepted: u32 = 0,
    mutated_refused: u32 = 0,
};

fn errorIndex(err: ParseError) u32 {
    const index: u32 = switch (err) {
        error.ListEmpty => 0,
        error.ListTooLong => 1,
        error.LineEmpty => 2,
        error.LineTooLong => 3,
        error.RangeInvalid => 4,
        error.FamilyWrong => 5,
        error.PrefixInvalid => 6,
        error.PrefixTooWide => 7,
        error.HostBitsSet => 8,
        error.RangeOverlap => 9,
        error.RangeReserved => 10,
    };
    assert(index < errors_count);
    return index;
}

fn bitsOf(family: Family) u8 {
    return if (family == .ip4) 32 else 128;
}

fn widestOf(family: Family) u8 {
    return if (family == .ip4) ranges.prefix_ip4_min else ranges.prefix_ip6_min;
}

/// `address` with every bit past the first `prefix` of `bits` cleared.
fn networkOf(address: u128, prefix: u32, bits: u8) u128 {
    assert(bits == 32 or bits == 128);
    assert(bits == 128 or address >> 32 == 0);
    if (prefix == 0) return 0;
    if (prefix >= bits) return address;
    const shift: u7 = @intCast(bits - prefix);
    return (address >> shift) << shift;
}

/// Whether two networks share an address: they agree on the bits of the shorter prefix.
fn overlapsModel(a: u128, a_prefix: u32, b: u128, b_prefix: u32, bits: u8) bool {
    assert(a_prefix > 0 and b_prefix > 0);
    assert(a_prefix <= bits and b_prefix <= bits);
    const shift: u7 = @intCast(bits - @min(a_prefix, b_prefix));
    return a >> shift == b >> shift;
}

fn reservedModel(address: u128, prefix: u32, family: Family) bool {
    assert(prefix > 0 and prefix <= bitsOf(family));
    const blocks: []const Block = if (family == .ip4) &reserved_ip4 else &reserved_ip6;
    for (blocks) |block| {
        if (overlapsModel(block.address, block.prefix, address, prefix, bitsOf(family))) return true;
    }
    return false;
}

/// The address's 16 bytes as the parser keeps them: IPv4 in the first four.
fn bytesOf(address: u128, family: Family) [16]u8 {
    var bytes: [16]u8 = @splat(0);
    switch (family) {
        .ip4 => std.mem.writeInt(u32, bytes[0..4], @intCast(address), .big),
        .ip6 => std.mem.writeInt(u128, &bytes, address, .big),
    }
    assert(family == .ip6 or std.mem.allEqual(u8, bytes[4..], 0));
    return bytes;
}

/// What parseList must do with the case's lines, judged in the order its doc gives.
fn expect(case: *const Case) Expected {
    var expected: Expected = .{ .err = null, .line = 0 };
    if (case.len > ranges.list_size_max) return .{ .err = error.ListTooLong, .line = 0 };
    if (case.len == 0) return .{ .err = error.ListEmpty, .line = 0 };
    const bits = bitsOf(case.family);
    var index: u32 = 0;
    while (index < case.line_count) : (index += 1) {
        assert(expected.accepted_count == index);
        expected.line = index + 1;
        if (index == ranges.ranges_max) return .{ .err = error.ListTooLong, .line = index + 1 };
        expected.err = judge(case, index) orelse blk: {
            const line = case.lines[index];
            for (expected.accepted[0..expected.accepted_count]) |earlier| {
                const other = case.lines[earlier];
                if (overlapsModel(other.address, other.prefix, line.address, line.prefix, bits)) {
                    break :blk error.RangeOverlap;
                }
            }
            break :blk null;
        };
        if (expected.err != null) return expected;
        expected.accepted[index] = index;
        expected.accepted_count += 1;
    }
    expected.line = 0;
    assert(expected.accepted_count == case.line_count);
    return expected;
}

/// What parseRange must say of one line on its own.
fn judge(case: *const Case, index: u32) ?ParseError {
    const line = case.lines[index];
    if (line.len == 0) return error.LineEmpty;
    if (line.len > ranges.range_text_max) return error.LineTooLong;
    if (line.family != case.family) return error.FamilyWrong;
    const bits = bitsOf(line.family);
    if (line.prefix_zeros or line.prefix > bits) return error.PrefixInvalid;
    if (line.prefix < widestOf(line.family)) return error.PrefixTooWide;
    if (networkOf(line.address, line.prefix, bits) != line.address) return error.HostBitsSet;
    if (reservedModel(line.address, line.prefix, line.family)) return error.RangeReserved;
    return null;
}

fn writeDecimal(case: *Case, value: u32) void {
    assert(value <= 999);
    var digits: [3]u8 = undefined;
    const written = std.fmt.printInt(&digits, value, 10, .lower, .{});
    case.append(digits[0..written]);
}

/// The address as nginx and Cloudflare write it: dotted IPv4, or IPv6 groups in either
/// case, padded or not, with a "::" over trailing zero groups or not.
fn writeAddress(random: std.Random, case: *Case, address: u128, family: Family) void {
    if (family == .ip4) {
        const bytes = bytesOf(address, .ip4);
        for (bytes[0..4], 0..) |byte, at| {
            if (at > 0) case.append(".");
            writeDecimal(case, byte);
        }
        return;
    }
    var groups: [8]u16 = undefined;
    var last_nonzero: u32 = 8;
    for (&groups, 0..) |*group, at| {
        group.* = @truncate(address >> @intCast(112 - 16 * at));
        if (group.* != 0) last_nonzero = @intCast(at);
    }
    // Compress the zero groups after the last nonzero one, when there are any.
    const written: u32 = if (last_nonzero == 8) 0 else last_nonzero + 1;
    const compress = written < 8 and random.boolean();
    const count: u32 = if (compress) written else 8;
    const case_kind: std.fmt.Case = if (random.boolean()) .lower else .upper;
    for (groups[0..count], 0..) |group, at| {
        if (at > 0) case.append(":");
        var digits: [4]u8 = undefined;
        const length = std.fmt.printInt(&digits, group, 16, case_kind, .{});
        if (random.uintLessThan(u8, 4) == 0) case.append("0000"[0 .. 4 - length]);
        case.append(digits[0..length]);
    }
    if (compress) case.append("::");
}

/// One address and prefix for a line of `family`, from one of three sources.
fn drawRange(random: std.Random, case: *const Case, family: Family, clean: bool) struct { u128, u32 } {
    const bits = bitsOf(family);
    const widest = widestOf(family);
    var address: u128 = if (family == .ip4) random.int(u32) else random.int(u128);
    var prefix: u32 = random.intRangeAtMost(u32, widest, bits);
    switch (if (clean) 0 else random.uintLessThan(u8, 4)) {
        // Inside or around an earlier line, when one is of this family.
        1 => if (case.line_count > 0) {
            const earlier = case.lines[random.uintLessThan(u32, case.line_count)];
            if (earlier.family == family) address = earlier.address;
        },
        // Inside a special-purpose block.
        2 => {
            const blocks: []const Block = if (family == .ip4) &reserved_ip4 else &reserved_ip6;
            const block = blocks[random.uintLessThan(usize, blocks.len)];
            const host = address ^ networkOf(address, block.prefix, bits);
            address = block.address | host;
        },
        else => {},
    }
    if (!clean and random.uintLessThan(u8, 4) == 0) prefix = random.uintAtMost(u32, bits + 3);
    // Host bits stay set one time in eight outside clean lists.
    if (clean or random.uintLessThan(u8, 8) != 0) address = networkOf(address, prefix, bits);
    assert(bits == 128 or address >> 32 == 0);
    return .{ address, prefix };
}

/// A clean range: one the model accepts after the lines so far, or the last draw tried.
fn drawClean(random: std.Random, case: *const Case) struct { u128, u32 } {
    const bits = bitsOf(case.family);
    var drawn = drawRange(random, case, case.family, true);
    var attempt: u32 = 0;
    while (attempt < 8) : (attempt += 1) {
        const address, const prefix = drawn;
        var fits = !reservedModel(address, prefix, case.family);
        for (case.lines[0..case.line_count]) |line| {
            if (fits and overlapsModel(line.address, line.prefix, address, prefix, bits)) fits = false;
        }
        if (fits) break;
        drawn = drawRange(random, case, case.family, true);
    }
    return drawn;
}

/// Appends one line, blank one time in forty outside clean lists.
fn generateLine(random: std.Random, case: *Case, clean: bool) void {
    assert(case.line_count < lines_max);
    assert(case.len + line_written_max <= text_cap);
    const other: Family = if (case.family == .ip4) .ip6 else .ip4;
    const family = if (!clean and random.uintLessThan(u8, 16) == 0) other else case.family;
    const address, const prefix = if (clean) drawClean(random, case) else drawRange(random, case, family, false);
    var line: Line = .{
        .start = case.len,
        .len = 0,
        .family = family,
        .address = address,
        .prefix = prefix,
        .prefix_zeros = !clean and random.uintLessThan(u8, 16) == 0,
    };
    if (clean or random.uintLessThan(u8, 40) != 0) {
        writeAddress(random, case, address, family);
        case.append("/");
        var zeros: u32 = if (line.prefix_zeros) random.intRangeAtMost(u32, 1, prefix_zeros_max) else 0;
        while (zeros > 0) : (zeros -= 1) case.append("0");
        writeDecimal(case, prefix);
    }
    line.len = case.len - line.start;
    assert(line.len <= line_written_max);
    case.lines[case.line_count] = line;
    case.line_count += 1;
}

fn generate(random: std.Random, case: *Case) void {
    assert(case.len == 0 and case.line_count == 0);
    if (case.mode == .size) {
        // One line of digits, one byte either side of the limit.
        case.len = random.intRangeAtMost(u32, ranges.list_size_max - 1, ranges.list_size_max + 2);
        @memset(case.text[0..case.len], '1');
        case.lines[0] = .{ .start = 0, .len = case.len, .family = case.family, .address = 0, .prefix = 0, .prefix_zeros = false };
        case.line_count = 1;
        return;
    }
    const long = random.uintLessThan(u8, 6) == 0;
    const count: u32 = if (long)
        random.intRangeAtMost(u32, ranges.ranges_max - 1, ranges.ranges_max + 1)
    else
        random.uintAtMost(u32, 8);
    const trailing_newline = random.boolean();
    while (case.line_count < count) {
        generateLine(random, case, case.mode != .model);
        // A blank last line is a line only when a newline ends it.
        const blank = case.lines[case.line_count - 1].len == 0;
        if (case.line_count < count or trailing_newline or blank) case.append("\n");
    }
    assert(case.line_count == count);
}

/// Changes the text once: a byte changed, put in or taken out.
fn mutate(random: std.Random, case: *Case) void {
    if (case.len == 0) return;
    const pool = "0123456789abcdefABCDEF:./\n x";
    const at = random.uintLessThan(u32, case.len);
    const byte = pool[random.uintLessThan(usize, pool.len)];
    switch (random.uintLessThan(u8, 3)) {
        0 => case.text[at] = byte,
        1 => {
            assert(case.len < text_cap);
            @memmove(case.text[at + 1 .. case.len + 1], case.text[at..case.len]);
            case.text[at] = byte;
            case.len += 1;
        },
        else => {
            @memmove(case.text[at .. case.len - 1], case.text[at + 1 .. case.len]);
            case.len -= 1;
        },
    }
}

fn sameError(a: ?ParseError, b: ?ParseError) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.? == b.?;
}

fn report(case: *const Case, comptime format: []const u8, args: anytype) Error {
    // The first lines are enough to tell the case; the seed replays the rest.
    const shown = case.slice()[0..@min(case.len, 240)];
    std.debug.print("fuzz cloudflare_ranges: {t} {t} list \"{s}\": ", .{ case.mode, case.family, shown });
    std.debug.print(format ++ "\n", args);
    return error.Mismatch;
}

/// The parser against the model: the same error and line, or exactly the ranges written.
fn checkModel(case: *const Case, list: *const ranges.List, got: ?ParseError, line: u32, counts: *Counts) Error!void {
    const expected = expect(case);
    if (!sameError(got, expected.err) or line != expected.line) {
        return report(case, "gave {any} at line {d}, the model {any} at line {d}", .{ got, line, expected.err, expected.line });
    }
    if (got != null) return;
    if (list.len != expected.accepted_count) return report(case, "kept {d} ranges, not {d}", .{ list.len, expected.accepted_count });
    for (list.slice(), expected.accepted[0..expected.accepted_count]) |range, index| {
        const written = case.lines[index];
        const bytes = bytesOf(written.address, written.family);
        if (!std.mem.eql(u8, range.text, case.lineText(index)) or range.prefix != written.prefix or
            !std.mem.eql(u8, &range.address, &bytes))
        {
            return report(case, "range {d} is {s} /{d}, not as written", .{ index + 1, range.text, range.prefix });
        }
    }
    try checkIpset(case, list);
    if (list.len == ranges.ranges_max) counts.parsed_full += 1;
}

/// The ipset rendered from a parsed list holds each range once, in the list's order.
fn checkIpset(case: *const Case, list: *const ranges.List) Error!void {
    assert(list.len >= 1);
    var buffer: [ranges.output_size_max]u8 = undefined;
    const xml = ranges.renderIpset(list, &buffer) catch return report(case, "ipset didn't fit", .{});
    var at: usize = 0;
    var entries: u32 = 0;
    for (list.slice()) |range| {
        var entry: [ranges.range_text_max + 32]u8 = undefined;
        const want = std.fmt.bufPrint(&entry, "  <entry>{s}</entry>\n", .{range.text}) catch
            return report(case, "entry for {s} didn't fit", .{range.text});
        const found = std.mem.findPos(u8, xml, at, want) orelse return report(case, "ipset lacks {s} in order", .{range.text});
        at = found + want.len;
        entries += 1;
    }
    if (std.mem.count(u8, xml, "<entry>") != entries) return report(case, "ipset has extra entries", .{});
}

/// A mutated list: refused with an empty list, or every range kept meets every rule.
fn checkMutated(case: *const Case, list: *const ranges.List, got: ?ParseError, line: u32) Error!void {
    const lines: u32 = @intCast(std.mem.count(u8, case.slice(), "\n") + 1);
    if (got) |err| {
        const whole = err == error.ListEmpty or (err == error.ListTooLong and line == 0);
        if (list.len != 0 or line > lines or (line == 0) != whole) return report(case, "refused {any} at line {d} with {d} kept", .{ err, line, list.len });
        return;
    }
    const ends_newline = case.len > 0 and case.text[case.len - 1] == '\n';
    if (line != 0 or list.len != lines - @intFromBool(ends_newline)) return report(case, "kept {d} of {d} lines", .{ list.len, lines });
    var pieces = std.mem.splitScalar(u8, case.slice(), '\n');
    const bits = bitsOf(case.family);
    for (list.slice(), 0..) |range, index| {
        const piece = pieces.next() orelse return report(case, "kept more ranges than lines", .{});
        const slash = std.mem.findScalar(u8, piece, '/') orelse return report(case, "kept {s} with no prefix", .{piece});
        const address = stdAddress(piece[0..slash], case.family) orelse return report(case, "kept {s}, not an address", .{piece});
        const prefix = std.fmt.parseInt(u8, piece[slash + 1 ..], 10) catch return report(case, "kept {s}'s prefix", .{piece});
        if (!std.mem.eql(u8, range.text, piece) or range.prefix != prefix or prefix < widestOf(case.family) or
            prefix > bits or piece[slash + 1] == '0' or !std.mem.eql(u8, &range.address, &bytesOf(address, case.family)) or
            networkOf(address, prefix, bits) != address or reservedModel(address, prefix, case.family))
        {
            return report(case, "kept {s} against the rules", .{piece});
        }
        for (list.slice()[0..index]) |earlier| {
            const other = stdAddress(earlier.text[0..std.mem.findScalar(u8, earlier.text, '/').?], case.family).?;
            if (overlapsModel(other, earlier.prefix, address, prefix, bits)) return report(case, "kept {s} overlapping {s}", .{ piece, earlier.text });
        }
    }
}

/// The standard library's reading of an address of `family`, as an integer.
fn stdAddress(text: []const u8, family: Family) ?u128 {
    switch (family) {
        .ip4 => {
            const parsed = std.Io.net.Ip4Address.parse(text, 0) catch return null;
            return std.mem.readInt(u32, &parsed.bytes, .big);
        },
        .ip6 => {
            const parsed = std.Io.net.Ip6Address.parse(text, 0) catch return null;
            return std.mem.readInt(u128, &parsed.bytes, .big);
        },
    }
}

fn step(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < iterations);
    const modes = [_]Mode{ .model, .model, .model, .clean, .clean, .clean, .mutated, .mutated, .size };
    var case: Case = .{
        .family = if (random.boolean()) .ip4 else .ip6,
        .mode = modes[random.uintLessThan(usize, modes.len)],
    };
    generate(random, &case);
    if (case.mode == .mutated) mutate(random, &case);
    var list: ranges.List = .{ .family = case.family };
    var where: ranges.Report = .{};
    var got: ?ParseError = null;
    ranges.parseList(case.slice(), case.family, &list, &where) catch |err| {
        got = err;
    };
    if (got != null and list.len != 0) return report(&case, "refused but kept {d} ranges", .{list.len});
    if (case.mode == .mutated) {
        try checkMutated(&case, &list, got, where.line);
        if (got == null) counts.mutated_accepted += 1 else counts.mutated_refused += 1;
    } else {
        try checkModel(&case, &list, got, where.line, counts);
    }
    if (got) |err| {
        counts.errors[errorIndex(err)] += 1;
        if (err == error.ListTooLong and where.line == 0) counts.refused_size += 1;
        if (err == error.ListTooLong and where.line == ranges.ranges_max + 1) counts.refused_count += 1;
    } else if (case.family == .ip4) counts.parsed_ip4 += 1 else counts.parsed_ip6 += 1;
}

fn reachedAll(counts: *const Counts) bool {
    assert(counts.iterations == iterations);
    for (counts.errors) |count| {
        if (count == 0) return false;
    }
    return counts.parsed_ip4 > 0 and counts.parsed_ip6 > 0 and counts.parsed_full > 0 and
        counts.refused_count > 0 and counts.refused_size > 0 and counts.mutated_accepted > 0 and
        counts.mutated_refused > 0;
}

pub fn run(seed: u64) Error!void {
    comptime assert(line_written_max > ranges.range_text_max);
    comptime assert(text_cap > ranges.list_size_max + 2);
    var prng = std.Random.DefaultPrng.init(seed ^ 0xc10d_f1a7e);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz cloudflare_ranges: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    std.debug.print("fuzz cloudflare_ranges: seed={d} errors={any} parsed ip4={d} ip6={d} full={d} refused count={d} size={d} mutated accepted={d} refused={d}\n", .{
        seed,                 counts.errors,       counts.parsed_ip4,       counts.parsed_ip6,      counts.parsed_full,
        counts.refused_count, counts.refused_size, counts.mutated_accepted, counts.mutated_refused,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
