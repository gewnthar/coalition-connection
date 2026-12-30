//! Contracts (roadmap core 74): a bounded parser for one page of ESI's contracts of a
//! character or a corporation.
//!
//! Job:
//!   Read one page of GET /characters/{id}/contracts or GET /corporations/{id}/contracts
//!   (the two give the same fields) into at most `page_rows_max` contracts, keeping only
//!   what the contract alerts need: the contract's ID, type, status and availability; who
//!   issued it, for which corporation, to whom, and who accepted it; its title, price,
//!   reward, collateral and volume; and its dates. Everything else is skipped.
//!
//!   A title is someone else's text: it is checked as UTF-8 with the rest of the body, cut
//!   at a character's edge after `title_size_max` bytes, and every control character in it
//!   becomes a space, so it can never break a line or the lists it is stored through. ISK
//!   amounts are kept in cents, rounded. More rows than a page holds, a value outside its
//!   range, or a contract given twice, are refused by name, never cut: ESI is outside
//!   data, so nothing here asserts on it.
//!
//! Inputs:
//!   ESI's answer bodies (untrusted).
//!
//! Outputs:
//!   Parsed contracts, or one of `ParseError`.
//!
//! Limits (src/constants.zig):
//!   contracts_page_rows_max, contracts_title_size_max, contracts_isk_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("../sso/json.zig");
const route = @import("route.zig");
const parts = @import("character_parts.zig");

pub const page_rows_max = constants.contracts_page_rows_max;
pub const title_size_max = constants.contracts_title_size_max;
/// The largest ISK amount kept, in whole ISK.
pub const isk_max = constants.contracts_isk_max;
/// The largest volume kept, in m³. Reason: a freighter's hold is under a million m³; a
/// thousand times that is far past any contract.
pub const volume_max: f64 = 1_000_000_000;
/// The most days a courier contract may give. Reason: EVE offers up to 30.
pub const days_max: u16 = 365;

const members_max: u32 = 32;

comptime {
    assert(page_rows_max >= 1_000 and page_rows_max <= std.math.maxInt(u16));
    assert(title_size_max >= 4 and title_size_max <= std.math.maxInt(u8));
    // Cents of the largest amount fit an int8 column.
    assert(isk_max <= std.math.maxInt(i64) / 100);
}

pub const ParseError = error{
    /// Not UTF-8, not JSON of the expected shape, or a value of the wrong type.
    AnswerSyntax,
    /// A required member missing, or a member given twice.
    FieldInvalid,
    /// An object with more than `members_max` members.
    MembersTooMany,
    /// A contract, character, corporation or alliance ID outside its range.
    IdInvalid,
    /// An amount, volume or number of days outside its range.
    NumberInvalid,
    /// A type, status or availability ESI's spec doesn't name.
    NameInvalid,
    /// A date that isn't "YYYY-MM-DDTHH:MM:SSZ".
    DateInvalid,
    /// More than `page_rows_max` contracts on a page.
    RowsTooMany,
    /// A contract given twice on a page.
    Repeated,
};

/// ESI's contract types, numbered as stored.
pub const Type = enum(u8) { unknown, item_exchange, auction, courier, loan };

/// ESI's contract statuses, numbered as stored.
pub const Status = enum(u8) {
    outstanding,
    in_progress,
    finished_issuer,
    finished_contractor,
    finished,
    cancelled,
    rejected,
    failed,
    deleted,
    reversed,
};

/// ESI's availabilities, numbered as stored.
pub const Availability = enum(u8) { public, personal, corporation, alliance };

pub const Contract = struct {
    contract_id: u32 = 0,
    issuer_id: u32 = 0,
    issuer_corporation_id: u32 = 0,
    /// To whom it is made out: a character, corporation or alliance; 0 for none.
    assignee_id: u32 = 0,
    /// Who accepted it; 0 while nobody has.
    acceptor_id: u32 = 0,
    for_corporation: bool = false,
    type: Type = .unknown,
    status: Status = .outstanding,
    availability: Availability = .public,
    price_cents: u64 = 0,
    reward_cents: u64 = 0,
    collateral_cents: u64 = 0,
    volume: f64 = 0,
    /// A courier contract's days to deliver once accepted; 0 for none.
    days_to_complete: u16 = 0,
    /// Unix seconds.
    issued: i64 = 0,
    expires: i64 = 0,
    accepted: ?i64 = null,
    completed: ?i64 = null,
    title_len: u8 = 0,
    title: [title_size_max]u8 = undefined,

    pub fn titleSlice(contract: *const Contract) []const u8 {
        assert(contract.title_len <= title_size_max);
        assert(std.unicode.utf8ValidateSlice(contract.title[0..contract.title_len]));
        return contract.title[0..contract.title_len];
    }
};

/// The fields the parser requires, for tools/esi_spec_check.zig: the same for both routes.
pub const spec_fields = [_][]const u8{
    "contract_id",    "issuer_id", "issuer_corporation_id", "for_corporation", "assignee_id",      "acceptor_id",
    "type",           "status",    "availability",          "date_issued",     "date_expired",     "title",
    "price",          "reward",    "collateral",            "volume",          "days_to_complete", "date_accepted",
    "date_completed",
};

const Field = enum {
    contract_id,
    issuer_id,
    issuer_corporation_id,
    for_corporation,
    assignee_id,
    acceptor_id,
    type,
    status,
    availability,
    date_issued,
    date_expired,
    title,
    price,
    reward,
    collateral,
    volume,
    days_to_complete,
    date_accepted,
    date_completed,
    unknown,
};

/// The fields every contract has: the first eleven.
const required_mask: u32 = (1 << 11) - 1;

comptime {
    assert(@backingInt(Field.date_expired) == 10);
    assert(spec_fields.len == std.enums.values(Field).len - 1);
    for (spec_fields, 0..) |name, index| assert(std.mem.eql(u8, name, @tagName(@as(Field, @fromBackingInt(@intCast(index))))));
}

/// Reads one page into `out`; returns how many contracts.
pub fn parsePage(body: []const u8, out: *[page_rows_max]Contract) ParseError!u16 {
    if (body.len >= std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(body)) return error.AnswerSyntax;
    var reader: json.Reader = .init(body);
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u16 = 0;
    while (count <= page_rows_max) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == page_rows_max) return error.RowsTooMany;
        try parseContract(&reader, &out[count]);
        for (out[0..count]) |*earlier| {
            if (earlier.contract_id == out[count].contract_id) return error.Repeated;
        }
    } else unreachable;
    reader.end() catch return error.AnswerSyntax;
    assert(count <= page_rows_max);
    assert(count == 0 or out[count - 1].contract_id >= 1);
    return count;
}

fn parseContract(reader: *json.Reader, contract: *Contract) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    contract.* = .{};
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(reader, members)) |field| : (members += 1) {
        if (field == .unknown) continue;
        const flag = @as(u32, 1) << @intCast(@backingInt(field));
        if ((seen & flag) != 0) return error.FieldInvalid;
        seen |= flag;
        try readField(reader, contract, field);
    }
    if ((seen & required_mask) != required_mask) return error.FieldInvalid;
    assert(contract.contract_id >= 1 and contract.issuer_id >= 1);
    assert(contract.title_len <= title_size_max);
}

fn readField(reader: *json.Reader, contract: *Contract, field: Field) ParseError!void {
    assert(field != .unknown);
    assert(reader.at > 0);
    switch (field) {
        .contract_id => contract.contract_id = try readId(reader, 1),
        .issuer_id => contract.issuer_id = try readId(reader, 1),
        .issuer_corporation_id => contract.issuer_corporation_id = try readId(reader, 1),
        .assignee_id => contract.assignee_id = try readId(reader, 0),
        .acceptor_id => contract.acceptor_id = try readId(reader, 0),
        .for_corporation => contract.for_corporation = reader.boolean() catch return error.AnswerSyntax,
        .type => contract.type = try readName(Type, reader),
        .status => contract.status = try readName(Status, reader),
        .availability => contract.availability = try readName(Availability, reader),
        .date_issued => contract.issued = try readDate(reader),
        .date_expired => contract.expires = try readDate(reader),
        .date_accepted => contract.accepted = try readDate(reader),
        .date_completed => contract.completed = try readDate(reader),
        .title => contract.title_len = try readText(reader, &contract.title),
        .price => contract.price_cents = try readIsk(reader),
        .reward => contract.reward_cents = try readIsk(reader),
        .collateral => contract.collateral_cents = try readIsk(reader),
        .volume => contract.volume = try readVolume(reader),
        .days_to_complete => {
            const days = reader.integer() catch return error.AnswerSyntax;
            if (days < 0 or days > days_max) return error.NumberInvalid;
            contract.days_to_complete = @intCast(days);
        },
        .unknown => unreachable,
    }
}

/// The next member's field, `.unknown` (its value skipped) for one the parser doesn't
/// keep, or null at the object's end.
fn nextMember(reader: *json.Reader, members: u32) ParseError!?Field {
    assert(members <= members_max);
    assert(reader.at > 0);
    var name: [32]u8 = undefined;
    const len = (reader.member(members == 0, &name) catch return error.AnswerSyntax) orelse return null;
    if (members == members_max) return error.MembersTooMany;
    const field: ?Field = if (len <= name.len) std.meta.stringToEnum(Field, name[0..len]) else null;
    if (field) |known| if (known != .unknown) return known;
    reader.skip() catch return error.AnswerSyntax;
    return .unknown;
}

fn readId(reader: *json.Reader, min: u32) ParseError!u32 {
    assert(min <= 1);
    const start = reader.at;
    const value = reader.integer() catch return error.AnswerSyntax;
    assert(reader.at > start);
    if (value < min or value > route.id_max) return error.IdInvalid;
    return @intCast(value);
}

fn readName(comptime Enum: type, reader: *json.Reader) ParseError!Enum {
    if (!reader.atString()) return error.AnswerSyntax;
    var text: [24]u8 = undefined;
    const len = reader.string(&text) catch return error.AnswerSyntax;
    if (len > text.len) return error.NameInvalid;
    const result = std.meta.stringToEnum(Enum, text[0..len]) orelse return error.NameInvalid;
    assert(std.mem.eql(u8, @tagName(result), text[0..len]));
    assert(len >= 4);
    return result;
}

pub fn readDate(reader: *json.Reader) ParseError!i64 {
    if (!reader.atString()) return error.AnswerSyntax;
    var text: [32]u8 = undefined;
    const len = reader.string(&text) catch return error.AnswerSyntax;
    if (len > text.len) return error.DateInvalid;
    const result = parts.parseDate(text[0..len]) catch return error.DateInvalid;
    assert(len >= 20 and len <= text.len);
    assert(result >= 0);
    return result;
}

/// An ISK amount, as cents rounded to the nearest.
pub fn readIsk(reader: *json.Reader) ParseError!u64 {
    const value = reader.float() catch return error.AnswerSyntax;
    if (!(value >= 0) or value > @as(f64, @floatFromInt(isk_max))) return error.NumberInvalid;
    const cents: u64 = @intFromFloat(@round(value * 100));
    assert(cents <= isk_max * 100);
    assert(value > 0 or cents == 0);
    return cents;
}

fn readVolume(reader: *json.Reader) ParseError!f64 {
    const value = reader.float() catch return error.AnswerSyntax;
    if (!(value >= 0) or value > volume_max) return error.NumberInvalid;
    // Kept to a thousandth of a m³, so it is written back in a few characters.
    const kept = @round(value * 1000) / 1000;
    assert(std.math.isFinite(kept));
    assert(kept <= volume_max);
    return kept;
}

/// Whether `point` is a control character, a line or paragraph separator, or a mark that
/// turns the text's direction: none of these may show in someone else's text.
fn hidden(point: u21) bool {
    assert(point <= 0x10ffff);
    const result = point < 0x20 or (point >= 0x7f and point <= 0x9f) or point == 0x200e or point == 0x200f or
        point == 0x2028 or point == 0x2029 or (point >= 0x202a and point <= 0x202e) or (point >= 0x2066 and point <= 0x2069);
    assert(!result or point != ' ');
    return result;
}

/// Keeps someone else's text (a contract's title, a project's name) into `out`: its first
/// `title_size_max` bytes, cut at a character's edge, with every control character made a
/// space. Returns the bytes kept.
pub fn readText(reader: *json.Reader, out: *[title_size_max]u8) ParseError!u8 {
    if (!reader.atString()) return error.AnswerSyntax;
    // One byte past the bound shows whether the cut falls inside a character.
    var text: [title_size_max + 1]u8 = undefined;
    const full = reader.string(&text) catch return error.AnswerSyntax;
    var len: u32 = @min(full, title_size_max);
    // Escapes may unescape to anything: the kept bytes are checked again.
    if (len < full) {
        // Back off to the start of a character: at most three continuation bytes.
        var steps: u8 = 0;
        while (steps < 4 and len > 0 and (text[len] & 0xc0) == 0x80) : (steps += 1) len -= 1;
    }
    if (!std.unicode.utf8ValidateSlice(text[0..len])) return error.AnswerSyntax;
    // Each control character, line or paragraph separator and direction mark becomes a
    // space; one space is never longer than what it replaces.
    var view = std.unicode.Utf8View.initUnchecked(text[0..len]);
    var it = view.iterator();
    const kept = out;
    var at: u32 = 0;
    var steps: u32 = 0;
    while (steps < len) : (steps += 1) {
        const piece = it.nextCodepointSlice() orelse break;
        const point = std.unicode.utf8Decode(piece) catch return error.AnswerSyntax;
        if (hidden(point)) {
            kept[at] = ' ';
            at += 1;
        } else {
            @memcpy(kept[at..][0..piece.len], piece);
            at += @intCast(piece.len);
        }
    }
    assert(at <= len);
    assert(std.unicode.utf8ValidateSlice(kept[0..at]));
    return @intCast(at);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const courier =
    \\{"acceptor_id":0,"assignee_id":98000001,"availability":"personal","buyout":0,"collateral":250000000.5,
    \\"contract_id":180000001,"date_expired":"2026-12-30T10:00:00Z","date_issued":"2026-12-26T10:00:00Z",
    \\"days_to_complete":3,"end_location_id":60003760,"for_corporation":false,"issuer_corporation_id":98000002,
    \\"issuer_id":2112000001,"price":0,"reward":12500000,"start_location_id":60008494,"status":"outstanding",
    \\"title":"Jita\u0000run\n","type":"courier","volume":12500.25}
;

const exchange =
    \\{"acceptor_id":2112000009,"assignee_id":0,"availability":"public","contract_id":180000002,
    \\"date_accepted":"2026-12-26T11:00:00Z","date_completed":"2026-12-26T11:00:00Z",
    \\"date_expired":"2027-01-09T10:00:00Z","date_issued":"2026-12-26T10:00:00Z","for_corporation":true,
    \\"issuer_corporation_id":98000002,"issuer_id":2112000001,"price":2.5,"status":"finished","type":"item_exchange"}
;

test "contracts: a page keeps who, what, how much and when, and skips the rest" {
    const static = struct {
        var rows: [page_rows_max]Contract = undefined;
    };
    const count = try parsePage("[" ++ courier ++ "," ++ exchange ++ "]", &static.rows);
    try testing.expectEqual(@as(u16, 2), count);
    const first = &static.rows[0];
    try testing.expectEqual(@as(u32, 180000001), first.contract_id);
    try testing.expectEqual(Type.courier, first.type);
    try testing.expectEqual(Status.outstanding, first.status);
    try testing.expectEqual(Availability.personal, first.availability);
    try testing.expectEqual(@as(u32, 98000001), first.assignee_id);
    try testing.expectEqual(@as(u32, 0), first.acceptor_id);
    try testing.expectEqual(@as(u64, 1_250_000_000), first.reward_cents);
    try testing.expectEqual(@as(u64, 25_000_000_050), first.collateral_cents);
    try testing.expectEqual(@as(u16, 3), first.days_to_complete);
    try testing.expectEqual(@as(f64, 12500.25), first.volume);
    try testing.expectEqualStrings("Jita run ", first.titleSlice());
    const marked = "[" ++ exchange[0 .. exchange.len - 1] ++ ",\"title\":\"a\\u202eb\\u0085c\\u2028d\\u00e9\"}]";
    _ = try parsePage(marked, &static.rows);
    try testing.expectEqualStrings("a b c d\u{e9}", static.rows[0].titleSlice());
    // A volume is kept to a thousandth of a m\u{b3}.
    _ = try parsePage("[" ++ exchange[0 .. exchange.len - 1] ++ ",\"volume\":5e-324}]", &static.rows);
    try testing.expectEqual(@as(f64, 0), static.rows[0].volume);
    _ = try parsePage("[" ++ courier ++ "," ++ exchange ++ "]", &static.rows);
    try testing.expectEqual(@as(?i64, null), first.accepted);
    const second = &static.rows[1];
    try testing.expect(second.for_corporation);
    try testing.expectEqual(Status.finished, second.status);
    try testing.expectEqual(@as(u64, 250), second.price_cents);
    try testing.expectEqual(@as(usize, 0), second.titleSlice().len);
    try testing.expect(second.accepted != null and second.completed != null);
    try testing.expectEqual(@as(u16, 0), try parsePage("[]", &static.rows));
}

test "contracts: a bad page is refused by name" {
    const static = struct {
        var rows: [page_rows_max]Contract = undefined;
    };
    const cases = [_]struct { body: []const u8, err: ParseError }{
        .{ .body = "{}", .err = error.AnswerSyntax },
        .{ .body = "[" ++ courier ++ "," ++ courier ++ "]", .err = error.Repeated },
        .{ .body = "[{\"contract_id\":1}]", .err = error.FieldInvalid },
        .{ .body = "[" ++ exchange[0 .. exchange.len - 1] ++ ",\"type\":\"courier\"}]", .err = error.FieldInvalid },
        .{ .body = "[" ++ exchange[0 .. exchange.len - 1] ++ ",\"volume\":-1}]", .err = error.NumberInvalid },
        .{ .body = "[" ++ exchange[0 .. exchange.len - 1] ++ ",\"reward\":1e16}]", .err = error.NumberInvalid },
        .{ .body = "[" ++ exchange[0 .. exchange.len - 1] ++ ",\"days_to_complete\":366}]", .err = error.NumberInvalid },
        .{ .body = "[" ++ exchange[0 .. exchange.len - 1] ++ ",\"title\":7}]", .err = error.AnswerSyntax },
        .{ .body = "[" ++ exchange[0 .. exchange.len - 1] ++ ",\"title\":\"\\ud800\"}]", .err = error.AnswerSyntax },
        .{ .body = "[" ++ courier[0 .. courier.len - 1] ++ ",\"date_accepted\":\"soon\"}]", .err = error.DateInvalid },
        .{ .body = "[{\"contract_id\":0}]", .err = error.IdInvalid },
        .{ .body = "[{\"acceptor_id\":-1}]", .err = error.IdInvalid },
        .{ .body = "[{\"status\":\"expired\"}]", .err = error.NameInvalid },
        .{ .body = "[{\"type\":\"buyback\"}]", .err = error.NameInvalid },
        .{ .body = "[\xff]", .err = error.AnswerSyntax },
    };
    for (cases) |case| try testing.expectError(case.err, parsePage(case.body, &static.rows));
}

test "contracts: a long title is cut at a character's edge" {
    const static = struct {
        var rows: [page_rows_max]Contract = undefined;
    };
    // All but one byte of "a", then a three-byte character, then more: the cut falls inside it.
    const long = @as([title_size_max - 1]u8, @splat('a')) ++ "\u{20ac}".* ++ @as([40]u8, @splat('b'));
    const body = "[" ++ exchange[0 .. exchange.len - 1] ++ ",\"title\":\"" ++ &long ++ "\"}]";
    _ = try parsePage(body, &static.rows);
    try testing.expectEqual(@as(usize, title_size_max - 1), static.rows[0].titleSlice().len);
    const exact = "[" ++ exchange[0 .. exchange.len - 1] ++ ",\"title\":\"" ++ &@as([title_size_max]u8, @splat('c')) ++ "\"}]";
    _ = try parsePage(exact, &static.rows);
    try testing.expectEqual(@as(usize, title_size_max), static.rows[0].titleSlice().len);
}

test "contracts: a page holds page_rows_max contracts; one more is refused" {
    const static = struct {
        var rows: [page_rows_max]Contract = undefined;
        var body: [(page_rows_max + 1) * 300]u8 = undefined;
    };
    for ([_]u32{ page_rows_max, page_rows_max + 1 }) |wanted| {
        var writer: std.Io.Writer = .fixed(&static.body);
        try writer.writeByte('[');
        for (0..wanted) |index| {
            if (index > 0) try writer.writeByte(',');
            try writer.print("{{\"contract_id\":{d},\"issuer_id\":1,\"issuer_corporation_id\":2,\"for_corporation\":false," ++
                "\"assignee_id\":0,\"acceptor_id\":0,\"type\":\"loan\",\"status\":\"deleted\",\"availability\":\"alliance\"," ++
                "\"date_issued\":\"2026-12-26T10:00:00Z\",\"date_expired\":\"2026-12-27T10:00:00Z\"}}", .{index + 1});
        }
        try writer.writeByte(']');
        if (wanted == page_rows_max) {
            try testing.expectEqual(@as(u16, page_rows_max), try parsePage(writer.buffered(), &static.rows));
        } else try testing.expectError(error.RowsTooMany, parsePage(writer.buffered(), &static.rows));
    }
}
