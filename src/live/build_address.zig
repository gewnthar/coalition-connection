//! The Build page's address (roadmap core 84): everything the pilot chose is in it, so a
//! plan can be bookmarked or sent to someone else, who sees their own items in it.
//!
//!   /build?q=<words> searches things by name. /build/<type> shows one, with these fields:
//!   n (how many, 1 to 1,000,000), me (a material efficiency of 0 to 10; none for the
//!   person's own best blueprint), at (where: npc_station, raitaru, azbel, sotiyo,
//!   athanor or tatara), rig (the rigs' material saving in percent, two decimals at
//!   most), tax (a structure's tax in percent, at most 10), sys (the solar system's name)
//!   and cargo (a hold in m³). A field missing, malformed or out of range is its default;
//!   a search or system name too long, not UTF-8 or badly escaped is refused, which
//!   leaves none.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const form = @import("form.zig");
const by_hand = @import("../industry/by_hand.zig");
const book = @import("../industry/book.zig");
const cost = @import("../industry/cost.zig");
const mine = @import("../industry/mine.zig");

pub const path = "/build";
pub const Structure = by_hand.Structure;
/// The largest hold the page takes, in m³: a freighter holds about a million.
pub const cargo_max: u32 = 100_000_000;

pub const Ask = struct {
    /// The thing shown; 0 for the search page.
    product: u32 = 0,
    search: [book.search_size_max]u8 = undefined,
    search_len: u8 = 0,
    /// A search was given but broke its limits.
    search_refused: bool = false,
    quantity: u32 = 1,
    /// A typed efficiency, or null for the person's own best blueprint.
    efficiency: ?u8 = null,
    structure: Structure = .npc_station,
    rigs_bp: u32 = 0,
    /// A structure's tax; an NPC station's is always `by_hand.npc_tax_bp`.
    tax_bp: u32 = 0,
    system: [mine.system_name_size_max]u8 = undefined,
    system_len: u8 = 0,
    system_refused: bool = false,
    /// A hold in m³, or 0 for none.
    cargo_m3: u32 = 0,

    pub fn searchSlice(ask: *const Ask) []const u8 {
        assert(ask.search_len <= book.search_size_max);
        assert(!ask.search_refused or ask.search_len == 0);
        return ask.search[0..ask.search_len];
    }

    pub fn systemSlice(ask: *const Ask) []const u8 {
        assert(ask.system_len <= mine.system_name_size_max);
        assert(!ask.system_refused or ask.system_len == 0);
        return ask.system[0..ask.system_len];
    }

    /// The tax that applies where the job is put.
    pub fn taxBp(ask: *const Ask) u32 {
        assert(ask.tax_bp <= by_hand.tax_max_bp);
        assert(ask.rigs_bp <= by_hand.rig_saving_max_bp);
        return if (ask.structure == .npc_station) by_hand.npc_tax_bp else ask.tax_bp;
    }
};

/// The product a target names, or 0 for the search page; null when the target isn't the
/// page's.
pub fn productOf(target: []const u8) ?u32 {
    assert(target.len <= constants.http_request_size_max);
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    const route = target[0..end];
    if (std.mem.eql(u8, route, path)) return 0;
    if (!std.mem.startsWith(u8, route, path ++ "/")) return null;
    const digits = route[path.len + 1 ..];
    const product = numberOf(digits, book.id_max) orelse return null;
    if (product == 0) return null;
    assert(product <= book.id_max);
    return product;
}

/// Parses the target's address into `ask`; the target must be the page's.
pub fn parse(target: []const u8, ask: *Ask) void {
    assert(target.len <= constants.http_request_size_max);
    ask.* = .{ .product = productOf(target).? };
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    const query = if (end < target.len) target[end + 1 ..] else "";
    var fields = std.mem.splitScalar(u8, query, '&');
    var count: u32 = 0;
    while (fields.next()) |field| : (count += 1) {
        assert(count <= query.len);
        const equals = std.mem.findScalar(u8, field, '=') orelse continue;
        parseField(ask, field[0..equals], field[equals + 1 ..]);
    }
    assert(ask.quantity >= 1 and ask.quantity <= cost.quantity_max);
    assert(ask.tax_bp <= by_hand.tax_max_bp and ask.rigs_bp <= by_hand.rig_saving_max_bp);
}

fn parseField(ask: *Ask, name: []const u8, value: []const u8) void {
    assert(name.len <= constants.http_request_size_max);
    assert(value.len <= constants.http_request_size_max);
    if (std.mem.eql(u8, name, "q")) {
        ask.search_refused = !decodeText(value, &ask.search, &ask.search_len);
    } else if (std.mem.eql(u8, name, "n")) {
        const quantity = numberOf(value, cost.quantity_max) orelse 1;
        ask.quantity = @max(quantity, 1);
    } else if (std.mem.eql(u8, name, "me")) {
        const efficiency = numberOf(value, cost.efficiency_max);
        ask.efficiency = if (efficiency) |number| @intCast(number) else null;
    } else if (std.mem.eql(u8, name, "at")) {
        ask.structure = std.meta.stringToEnum(Structure, value) orelse .npc_station;
    } else if (std.mem.eql(u8, name, "rig")) {
        ask.rigs_bp = percentOf(value, by_hand.rig_saving_max_bp) orelse 0;
    } else if (std.mem.eql(u8, name, "tax")) {
        ask.tax_bp = percentOf(value, by_hand.tax_max_bp) orelse 0;
    } else if (std.mem.eql(u8, name, "sys")) {
        ask.system_refused = !decodeText(value, &ask.system, &ask.system_len);
    } else if (std.mem.eql(u8, name, "cargo")) {
        ask.cargo_m3 = numberOf(value, cargo_max) orelse 0;
    }
}

/// Decodes a form value, trimmed of spaces, into `out`; false (leaving it empty) when it
/// is too long, badly escaped, not UTF-8 or holds a control character.
fn decodeText(encoded: []const u8, out: []u8, len: *u8) bool {
    assert(out.len <= std.math.maxInt(u8));
    assert(encoded.len <= constants.http_request_size_max);
    len.* = 0;
    if (encoded.len > out.len * 3) return false;
    var decoded_buffer: [book.search_size_max * 3]u8 = undefined;
    const decoded = form.decode(encoded, &decoded_buffer) catch return false;
    const trimmed = std.mem.trim(u8, decoded, " ");
    if (trimmed.len > out.len or !std.unicode.utf8ValidateSlice(trimmed)) return false;
    for (trimmed) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    @memcpy(out[0..trimmed.len], trimmed);
    len.* = @intCast(trimmed.len);
    assert(len.* <= out.len);
    return true;
}

/// Decimal digits up to `max`; null for anything else.
fn numberOf(digits: []const u8, max: u32) ?u32 {
    assert(max > 0);
    assert(digits.len <= constants.http_request_size_max);
    if (digits.len == 0 or digits.len > 10) return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    const value = std.fmt.parseUnsigned(u64, digits, 10) catch return null;
    if (value > max) return null;
    return @intCast(value);
}

/// A percent with at most two decimals ("2", "2.4", "2.45") in basis points, up to
/// `max_bp`; null for anything else.
pub fn percentOf(text: []const u8, max_bp: u32) ?u32 {
    assert(max_bp <= by_hand.whole_bp);
    assert(text.len <= constants.http_request_size_max);
    const point = std.mem.findScalar(u8, text, '.') orelse text.len;
    const whole = numberOf(text[0..point], 100) orelse return null;
    var fraction: u32 = 0;
    if (point < text.len) {
        const decimals = text[point + 1 ..];
        if (decimals.len == 0 or decimals.len > 2) return null;
        fraction = numberOf(decimals, 99) orelse return null;
        if (decimals.len == 1) fraction *= 10;
    }
    const bp = whole * 100 + fraction;
    if (bp > max_bp) return null;
    return bp;
}

const testing = std.testing;

test "build address: the path names the page and the thing" {
    try testing.expectEqual(@as(?u32, 0), productOf("/build"));
    try testing.expectEqual(@as(?u32, 0), productOf("/build?q=rif"));
    try testing.expectEqual(@as(?u32, 587), productOf("/build/587?n=2"));
    try testing.expectEqual(@as(?u32, null), productOf("/build/"));
    try testing.expectEqual(@as(?u32, null), productOf("/build/0"));
    try testing.expectEqual(@as(?u32, null), productOf("/build/x"));
    try testing.expectEqual(@as(?u32, null), productOf("/build/2147483648"));
    try testing.expectEqual(@as(?u32, null), productOf("/builds"));
    try testing.expectEqual(@as(?u32, null), productOf("/build/587/"));
}

test "build address: every field reads, and a bad one is its default" {
    var ask: Ask = .{};
    parse("/build/587?n=12&me=7&at=sotiyo&rig=2.4&tax=1.5&sys=Jita%20&cargo=60000", &ask);
    try testing.expectEqual(@as(u32, 587), ask.product);
    try testing.expectEqual(@as(u32, 12), ask.quantity);
    try testing.expectEqual(@as(?u8, 7), ask.efficiency);
    try testing.expectEqual(Structure.sotiyo, ask.structure);
    try testing.expectEqual(@as(u32, 240), ask.rigs_bp);
    try testing.expectEqual(@as(u32, 150), ask.tax_bp);
    try testing.expectEqualStrings("Jita", ask.systemSlice());
    try testing.expectEqual(@as(u32, 60000), ask.cargo_m3);
    parse("/build/587?n=0&me=11&at=moon&rig=20.01&tax=10.5&cargo=-1&sys=%zz", &ask);
    try testing.expectEqual(@as(u32, 1), ask.quantity);
    try testing.expectEqual(@as(?u8, null), ask.efficiency);
    try testing.expectEqual(Structure.npc_station, ask.structure);
    try testing.expectEqual(@as(u32, 0), ask.rigs_bp);
    try testing.expectEqual(@as(u32, 0), ask.tax_bp);
    try testing.expectEqual(@as(u32, 0), ask.cargo_m3);
    try testing.expect(ask.system_refused and ask.system_len == 0);
    parse("/build/587?n=1000001", &ask);
    try testing.expectEqual(@as(u32, 1), ask.quantity);
    parse("/build/587?n=1000000&tax=10", &ask);
    try testing.expectEqual(@as(u32, cost.quantity_max), ask.quantity);
    try testing.expectEqual(@as(u32, 1000), ask.tax_bp);
    try testing.expectEqual(by_hand.npc_tax_bp, ask.taxBp());
}

test "build address: a search too long or with a control byte is refused" {
    var ask: Ask = .{};
    parse("/build?q=rif+ter", &ask);
    try testing.expectEqualStrings("rif ter", ask.searchSlice());
    const long: [65]u8 = @splat('a');
    parse("/build?q=" ++ long, &ask);
    try testing.expect(ask.search_refused and ask.search_len == 0);
    parse("/build?q=a%0Ab", &ask);
    try testing.expect(ask.search_refused);
    parse("/build?q=%FF", &ask);
    try testing.expect(ask.search_refused);
}

test "build address: percents take at most two decimals" {
    try testing.expectEqual(@as(?u32, 200), percentOf("2", 2000));
    try testing.expectEqual(@as(?u32, 205), percentOf("2.05", 2000));
    try testing.expectEqual(@as(?u32, 250), percentOf("2.5", 2000));
    try testing.expectEqual(@as(?u32, null), percentOf("2.", 2000));
    try testing.expectEqual(@as(?u32, null), percentOf(".5", 2000));
    try testing.expectEqual(@as(?u32, null), percentOf("2.555", 2000));
    try testing.expectEqual(@as(?u32, null), percentOf("2.5.5", 2000));
    try testing.expectEqual(@as(?u32, null), percentOf("21", 2000));
}
