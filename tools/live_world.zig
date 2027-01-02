//! The live check's world: what the stand-in (tools/live_stand_in.zig) holds for EVE and
//! Discord, the functions that answer each route from it, and the verbs by which the
//! check changes it between steps.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const stand_in = @import("live_stand_in.zig");
const Request = stand_in.Request;
const Answer = stand_in.Answer;

/// The characters, as tools/live_check.sh signs their tokens: two people's mains, then the
/// first person's second character, whose ID is lower.
pub const pilot_one: u32 = 2112000001;
pub const pilot_two: u32 = 2112000002;
pub const pilot_alt: u32 = 2112000000;
/// Someone else, in no corporation of the check's: the other side of most contracts.
pub const outsider: u32 = 2112000099;
pub const corp_one: u32 = 98000001;
pub const corp_two: u32 = 98000002;
pub const corp_big: u32 = 98000003;
pub const system_id: u32 = 30000142;
pub const station_id: u32 = 60003760;
pub const structure_id: u64 = 1035466617946;
pub const planet_id: u32 = 40009077;

const characters_max: u32 = 3;
pub const contracts_max: u32 = 32;
const title_size_max: u32 = 96;
const posts_size_max: u32 = 128 * 1024;
const corporations_max: u32 = 4;

pub const Character = struct {
    id: u32,
    name: []const u8,
    corp: u32,
    /// The corporation it was in before its last move, whose contracts it may no longer read.
    left: u32 = 0,
    /// When its skill queue ends; 0 for an empty queue.
    queue_end: u64 = 0,
    /// When its one industry job ends; 0 for none.
    job_end: u64 = 0,
    /// When the reinforcement of its one mercenary den ends; 0 when it isn't reinforced.
    den_reinforced: u64 = 0,
    /// When its extractor stops.
    extractor_end: u64 = 0,
    /// When its colony last changed, as EVE's list says: the app reads a colony's layout
    /// again only once that moves. 0 until the check sets an extractor.
    colony_update: u64 = 0,
};

pub const Contract = struct {
    corporation: bool,
    owner: u32,
    id: u64,
    kind: []const u8,
    status: []const u8,
    issuer: u32,
    assignee: u32,
    acceptor: u32,
    issued: u64,
    expires: u64,
    title: [title_size_max]u8,
    title_len: u8,
};

pub const World = struct {
    started: u64,
    requests: u64 = 0,
    meant: u64 = 0,
    refused: u64 = 0,
    characters: [characters_max]Character,
    contracts: [contracts_max]Contract = undefined,
    contracts_len: u32 = 0,
    pages: [corporations_max]u16 = @splat(1),
    /// The first corporation's one project: how far it is, and the cursor it last changed
    /// at (0 while there is none).
    project_current: u64 = 0,
    project_changed: u32 = 0,
    modulus: [256]u8,
    tokens: [characters_max][2048]u8 = undefined,
    token_lens: [characters_max]u16 = @splat(0),
    posts: [posts_size_max]u8 = undefined,
    posts_len: u32 = 0,
    /// Requests answered by each route of the stand-in's table, by its index there.
    hits: [64]u32 = @splat(0),

    pub fn now(world: *const World) u64 {
        assert(world.started > 0);
        var ts: linux.timespec = undefined;
        assert(linux.errno(linux.clock_gettime(.REALTIME, &ts)) == .SUCCESS);
        assert(ts.sec > 0);
        return @intCast(ts.sec);
    }

    /// A request the stand-in can't answer: counted, and logged for the check's output.
    pub fn unexpected(world: *World, request: *const Request, why: []const u8) void {
        assert(why.len > 0);
        assert(request.path.len > 0);
        world.refused += 1;
        std.debug.print("stand-in: refused {s} {s}{s} ({s}): {s}\n", .{ request.method, request.host, request.path, request.query, why });
    }

    pub fn unexpectedRaw(world: *World, why: []const u8) void {
        assert(why.len > 0);
        assert(world.started > 0);
        world.refused += 1;
        std.debug.print("stand-in: refused {s}\n", .{why});
    }

    pub fn character(world: *World, id: u64) ?*Character {
        assert(world.started > 0);
        assert(characters_max == world.characters.len);
        for (&world.characters) |*c| if (c.id == id) return c;
        return null;
    }

    fn corpIndex(corp: u64) ?u32 {
        assert(corporations_max > 3);
        return switch (corp) {
            corp_one => 0,
            corp_two => 1,
            corp_big => 2,
            else => null,
        };
    }
};

pub fn init(world: *World, started: u64, modulus_hex: []const u8) !void {
    assert(started > 0);
    if (modulus_hex.len != 512) return error.ModulusInvalid;
    world.* = .{
        .started = started,
        .characters = .{
            .{ .id = pilot_one, .name = "Live Pilot One", .corp = corp_one },
            .{ .id = pilot_two, .name = "Live Pilot Two", .corp = corp_one },
            .{ .id = pilot_alt, .name = "Live Pilot Alt", .corp = corp_one },
        },
        .modulus = undefined,
    };
    _ = std.fmt.hexToBytes(&world.modulus, modulus_hex) catch return error.ModulusInvalid;
    assert(world.contracts_len == 0);
}

// The dates, from Unix seconds: ISO 8601 for ESI's bodies, IMF-fixdate for its headers.

const Civil = struct { year: u32, month: u8, day: u8, hour: u8, minute: u8, second: u8, weekday: u8 };

/// Days to a calendar date, by Howard Hinnant's algorithm for days from 1970-01-01.
fn civil(seconds: u64) Civil {
    assert(seconds < 1 << 40);
    const days: u64 = seconds / 86_400;
    const rest: u64 = seconds % 86_400;
    const z: u64 = days + 719_468;
    const era: u64 = z / 146_097;
    const doe: u64 = z - era * 146_097;
    const yoe: u64 = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const day: u64 = doy - (153 * mp + 2) / 5 + 1;
    const month: u64 = if (mp < 10) mp + 3 else mp - 9;
    const year: u64 = yoe + era * 400 + @intFromBool(month <= 2);
    assert(month >= 1 and month <= 12);
    return .{
        .year = @intCast(year),
        .month = @intCast(month),
        .day = @intCast(day),
        .hour = @intCast(rest / 3600),
        .minute = @intCast((rest % 3600) / 60),
        .second = @intCast(rest % 60),
        .weekday = @intCast((days + 4) % 7),
    };
}

pub fn isoDate(seconds: u64, out: *[20]u8) []const u8 {
    assert(seconds > 0);
    const c = civil(seconds);
    const text = std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ c.year, c.month, c.day, c.hour, c.minute, c.second }) catch unreachable;
    assert(text.len == 20);
    return text;
}

pub fn imfDate(seconds: u64, out: *[29]u8) []const u8 {
    assert(seconds > 0);
    const days = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const c = civil(seconds);
    const text = std.fmt.bufPrint(out, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{ days[c.weekday], c.day, months[c.month - 1], c.year, c.hour, c.minute, c.second }) catch unreachable;
    assert(text.len == 29);
    return text;
}

// SSO.

/// The character a request's bearer token names, from its `sub`; the stand-in signed it, so
/// its signature needs no check here.
fn bearer(request: *const Request) ?u32 {
    assert(request.path.len > 0);
    const header = request.authorization orelse return null;
    if (!std.mem.startsWith(u8, header, "Bearer ")) return null;
    var parts = std.mem.splitScalar(u8, header["Bearer ".len..], '.');
    _ = parts.next();
    const encoded = parts.next() orelse return null;
    var decoded: [2048]u8 = undefined;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const len = decoder.calcSizeForSlice(encoded) catch return null;
    if (len > decoded.len) return null;
    decoder.decode(decoded[0..len], encoded) catch return null;
    const sub = "\"sub\":\"CHARACTER:EVE:";
    const at = std.mem.find(u8, decoded[0..len], sub) orelse return null;
    const start = at + sub.len;
    if (len - start < 10) return null;
    const digits = decoded[start..][0..10];
    assert(start + digits.len <= len);
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

/// The token endpoint: a code `c<ID>` or a refresh token `r<ID>` gets that character's
/// access token, which tools/live_check.sh signed.
pub fn token(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    assert(world.started > 0);
    const basic = request.authorization orelse "";
    const marker = if (std.mem.find(u8, request.body, "code=c")) |at| at + "code=c".len else if (std.mem.find(u8, request.body, "refresh_token=r")) |at| at + "refresh_token=r".len else null;
    if (!std.mem.startsWith(u8, basic, "Basic ") or marker == null or request.body.len < marker.? + 10) {
        world.unexpected(request, "a token request without a client or a code");
        answer.status = 400;
        answer.body.writeAll("{\"error\":\"invalid_request\"}") catch unreachable;
        return;
    }
    const id = std.fmt.parseInt(u32, request.body[marker.?..][0..10], 10) catch 0;
    const index = for (world.characters, 0..) |c, i| {
        if (c.id == id) break i;
    } else null;
    if (index == null or world.token_lens[index.?] == 0) {
        world.unexpected(request, "a code for no character");
        answer.status = 400;
        answer.body.writeAll("{\"error\":\"invalid_grant\"}") catch unreachable;
        return;
    }
    const jwt = world.tokens[index.?][0..world.token_lens[index.?]];
    answer.body.print("{{\"access_token\":\"{s}\",\"expires_in\":1199,\"token_type\":\"Bearer\",\"refresh_token\":\"r{d}\"}}", .{ jwt, id }) catch unreachable;
}

pub fn keySet(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    var n: [342]u8 = undefined;
    const encoded = std.base64.url_safe_no_pad.Encoder.encode(&n, &world.modulus);
    assert(encoded.len == 342);
    answer.body.print("{{\"keys\":[{{\"alg\":\"RS256\",\"e\":\"AQAB\",\"kid\":\"live-check\",\"kty\":\"RSA\",\"n\":\"{s}\",\"use\":\"sig\"}}]}}", .{encoded}) catch unreachable;
    answer.cache_s = 300;
}

// ESI.

/// The IDs of a JSON array of numbers, as the app posts them; null when malformed.
fn ids(body: []const u8, out: []u64) ?[]u64 {
    assert(out.len > 0);
    const inner = std.mem.trim(u8, body, " \r\n");
    if (inner.len < 2 or inner[0] != '[' or inner[inner.len - 1] != ']') return null;
    var len: usize = 0;
    var it = std.mem.splitScalar(u8, inner[1 .. inner.len - 1], ',');
    while (it.next()) |word| {
        if (len == out.len) return null;
        out[len] = std.fmt.parseInt(u64, std.mem.trim(u8, word, " "), 10) catch return null;
        len += 1;
    }
    assert(len <= out.len);
    return out[0..len];
}

pub fn affiliation(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    var buffer: [1000]u64 = undefined;
    const asked = ids(request.body, &buffer) orelse return refuseBody(world, request, answer);
    answer.body.writeByte('[') catch unreachable;
    var first = true;
    for (asked) |id| {
        const c = world.character(id) orelse continue;
        if (!first) answer.body.writeByte(',') catch unreachable;
        first = false;
        answer.body.print("{{\"character_id\":{d},\"corporation_id\":{d}}}", .{ c.id, c.corp }) catch unreachable;
    }
    answer.body.writeByte(']') catch unreachable;
    answer.cache_s = 3600;
}

pub fn names(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    var buffer: [1000]u64 = undefined;
    const asked = ids(request.body, &buffer) orelse return refuseBody(world, request, answer);
    answer.body.writeByte('[') catch unreachable;
    var first = true;
    for (asked) |id| {
        var category: []const u8 = "corporation";
        var name: []const u8 = "";
        if (world.character(id)) |c| {
            category = "character";
            name = c.name;
        } else if (id == outsider) {
            category = "character";
            name = "Live Outsider";
        } else name = switch (id) {
            corp_one => "Live Corp One",
            corp_two => "Live Corp Two",
            corp_big => "Live Corp Big",
            else => continue,
        };
        if (!first) answer.body.writeByte(',') catch unreachable;
        first = false;
        answer.body.print("{{\"id\":{d},\"category\":\"{s}\",\"name\":\"{s}\"}}", .{ id, category, name }) catch unreachable;
    }
    answer.body.writeByte(']') catch unreachable;
}

fn refuseBody(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    world.unexpected(request, "a malformed body");
    answer.status = 400;
    answer.body.writeAll("{\"error\":\"malformed body\"}") catch unreachable;
}

/// The number in a path's `segment`th part (from 0, after the leading slash).
fn pathId(path: []const u8, segment: u32) u64 {
    assert(path.len > 0 and path[0] == '/');
    assert(segment < 8);
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    var at: u32 = 0;
    while (parts.next()) |part| : (at += 1) {
        if (at == segment) return std.fmt.parseInt(u64, part, 10) catch 0;
    }
    return 0;
}

/// The character a character route names, when the request's token is that character's;
/// otherwise a 403 (counted: the app never asks with another's token) and null.
fn own(world: *World, request: *const Request, answer: *Answer) ?*Character {
    assert(request.path.len > 0);
    const id = pathId(request.path, 1);
    const holder = bearer(request);
    if (holder == null or holder.? != id or world.character(id) == null) {
        world.unexpected(request, "a token for another character");
        answer.status = 403;
        answer.body.writeAll("{\"error\":\"token not valid for scope\"}") catch unreachable;
        return null;
    }
    return world.character(id).?;
}

pub fn skills(world: *World, request: *const Request, answer: *Answer) void {
    _ = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.body.writeAll("{\"skills\":[{\"skill_id\":3300,\"trained_skill_level\":5,\"active_skill_level\":5,\"skillpoints_in_skill\":256000},{\"skill_id\":3402,\"trained_skill_level\":4,\"active_skill_level\":4,\"skillpoints_in_skill\":45255}],\"total_sp\":301255,\"unallocated_sp\":0}") catch unreachable;
    answer.cache_s = 120;
    answer.group = "char-detail";
}

pub fn skillQueue(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.cache_s = 120;
    answer.group = "char-detail";
    if (c.queue_end == 0) return answer.body.writeAll("[]") catch unreachable;
    var start: [20]u8 = undefined;
    var finish: [20]u8 = undefined;
    answer.body.print("[{{\"queue_position\":0,\"skill_id\":3402,\"finished_level\":5,\"start_date\":\"{s}\",\"finish_date\":\"{s}\",\"training_start_sp\":45255,\"level_start_sp\":45255,\"level_end_sp\":256000}}]", .{ isoDate(world.started - 86_400, &start), isoDate(c.queue_end, &finish) }) catch unreachable;
}

pub const job_id: u32 = 229136101;
pub const job_runs: u32 = 10;

/// GET /characters/{id}/industry/jobs, as the spec says: no paging, finished jobs left out;
/// the character's one job building Rifters while it has one, else none.
pub fn industryJobs(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.cache_s = 300;
    answer.group = "char-industry";
    if (c.job_end == 0) return answer.body.writeAll("[]") catch unreachable;
    var start: [20]u8 = undefined;
    var end: [20]u8 = undefined;
    answer.body.print("[{{\"activity_id\":1,\"blueprint_id\":1015116533326,\"blueprint_location_id\":{[station]d},\"blueprint_type_id\":691," ++
        "\"cost\":118.01,\"duration\":3600,\"end_date\":\"{[end]s}\",\"facility_id\":{[station]d},\"installer_id\":{[who]d},\"job_id\":{[job]d}," ++
        "\"licensed_runs\":200,\"output_location_id\":{[station]d},\"probability\":1,\"product_type_id\":587,\"runs\":{[runs]d}," ++
        "\"start_date\":\"{[start]s}\",\"station_id\":{[station]d},\"status\":\"active\"}}]", .{
        .station = station_id,
        .end = isoDate(c.job_end, &end),
        .who = c.id,
        .job = job_id,
        .runs = job_runs,
        .start = isoDate(world.started - 3600, &start),
    }) catch unreachable;
}

/// Each character's one mercenary den, on one planet, and the one operation it offers.
pub const den_planet: u32 = 40009081;
pub const den_dungeon: u32 = 85231;
const den_id_base: u64 = 1_000_000_000_000;

fn denId(c: *const Character) u64 {
    assert(c.id > 0);
    return den_id_base + c.id;
}

/// The operation's UUID: its last twelve digits are the character's ID.
fn operationId(c: *const Character, out: *[36]u8) []const u8 {
    assert(c.id > 0);
    return std.fmt.bufPrint(out, "0f1e2d3c-4b5a-4978-8796-{d:0>12}", .{c.id}) catch unreachable;
}

/// GET /characters/{id}/structures/mercenary-dens, as the spec says: an object of the list.
pub fn mercenaryDens(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.cache_s = 3600;
    answer.group = "char-structure";
    answer.body.print("{{\"mercenary_dens\":[{{\"id\":{d},\"planet_id\":{d}}}]}}", .{ denId(c), den_planet }) catch unreachable;
}

/// GET /characters/{id}/structures/mercenary-dens/{den}: its state, skyhook, infomorphs and
/// evolution, and the end of its reinforcement while it has one.
pub fn mercenaryDen(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    answer.group = "char-structure";
    if (pathId(request.path, 4) != denId(c)) {
        world.unexpected(request, "a den the stand-in never listed");
        answer.status = 404;
        return answer.body.writeAll("{\"error\":\"Mercenary den not found\"}") catch unreachable;
    }
    answer.cache_s = 3600;
    answer.body.print("{{\"id\":{d},\"type_id\":85230,\"state\":\"{s}\",\"skyhook\":{{\"id\":{d},\"corporation_id\":{d},\"planet_id\":{d}}}," ++
        "\"infomorphs\":{{\"amount\":120}},\"evolution\":{{\"anarchy\":{{\"amount\":3,\"level\":\"Level1\"}},\"development\":{{\"amount\":50,\"level\":\"Level2\"}}}}", .{
        denId(c), if (c.den_reinforced > 0) "Paused" else "Running", denId(c) + 1, c.corp, den_planet,
    }) catch unreachable;
    var end: [20]u8 = undefined;
    if (c.den_reinforced > 0) answer.body.print(",\"reinforcement_timer\":{{\"end\":\"{s}\"}}", .{isoDate(c.den_reinforced, &end)}) catch unreachable;
    answer.body.writeByte('}') catch unreachable;
}

/// GET /characters/{id}/mercenary-tactical-operations: the one operation its den offers.
pub fn denOperations(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.cache_s = 300;
    answer.group = "char-activity";
    var id: [36]u8 = undefined;
    answer.body.print("{{\"operations\":[{{\"id\":\"{s}\",\"mercenary_den_id\":{d}}}]}}", .{ operationId(c, &id), denId(c) }) catch unreachable;
}

/// GET /characters/{id}/mercenary-tactical-operations/{operation}: available, for two days.
pub fn denOperation(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    answer.group = "char-activity";
    var id: [36]u8 = undefined;
    if (!std.mem.endsWith(u8, request.path, operationId(c, &id))) {
        world.unexpected(request, "an operation the stand-in never listed");
        answer.status = 404;
        return answer.body.writeAll("{\"error\":\"Operation not found\"}") catch unreachable;
    }
    answer.cache_s = 300;
    var expires: [20]u8 = undefined;
    answer.body.print("{{\"id\":\"{s}\",\"mercenary_den_id\":{d},\"dungeon_type_id\":{d},\"expires\":\"{s}\",\"state\":\"Available\"}}", .{
        operationId(c, &id), denId(c), den_dungeon, isoDate(world.started + 2 * 86_400, &expires),
    }) catch unreachable;
}

pub fn location(world: *World, request: *const Request, answer: *Answer) void {
    _ = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.body.print("{{\"solar_system_id\":{d},\"station_id\":{d}}}", .{ system_id, station_id }) catch unreachable;
    answer.cache_s = 5;
    answer.group = "char-location";
}

pub fn ship(world: *World, request: *const Request, answer: *Answer) void {
    _ = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.body.writeAll("{\"ship_type_id\":587,\"ship_name\":\"Live Rifter\",\"ship_item_id\":1000000016835}") catch unreachable;
    answer.cache_s = 5;
    answer.group = "char-location";
}

pub fn wallet(world: *World, request: *const Request, answer: *Answer) void {
    _ = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.body.writeAll("1234567.89") catch unreachable;
    answer.cache_s = 120;
    answer.group = "char-wallet";
}

pub fn attributes(world: *World, request: *const Request, answer: *Answer) void {
    _ = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.body.writeAll("{\"bonus_remaps\":1,\"charisma\":17,\"intelligence\":27,\"memory\":21,\"perception\":20,\"willpower\":19}") catch unreachable;
    answer.cache_s = 120;
    answer.group = "char-detail";
}

pub fn journal(world: *World, request: *const Request, answer: *Answer) void {
    _ = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.body.writeAll("[]") catch unreachable;
    answer.cache_s = 3600;
    answer.pages = 1;
    answer.group = "char-wallet";
}

/// The one fleet of the check: pilot one is its boss, with pilot two and a character the
/// app doesn't know. Anyone else is in no fleet, as ESI says with a 404.
pub const fleet_id: u64 = 1234500000001;
pub const fleet_stranger: u32 = 2119999999;

pub fn fleet(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.cache_s = 5;
    answer.group = "fleet";
    if (c.id != pilot_one) {
        answer.status = 404;
        answer.body.writeAll("{\"error\":\"Character is not in a fleet\"}") catch unreachable;
        return;
    }
    answer.body.print("{{\"fleet_boss_id\":{d},\"fleet_id\":{d},\"role\":\"fleet_commander\",\"squad_id\":-1,\"wing_id\":-1}}", .{ pilot_one, fleet_id }) catch unreachable;
}

/// The fleet's members, only for its boss's token: anyone else is refused as ESI refuses.
pub fn fleetMembers(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.path.len > 0);
    answer.cache_s = 5;
    answer.group = "fleet";
    if (pathId(request.path, 1) != fleet_id or bearer(request) != pilot_one) {
        world.unexpected(request, "a fleet's members asked by someone not its boss");
        answer.status = 404;
        answer.body.writeAll("{\"error\":\"The fleet does not exist or you don't have access to it!\"}") catch unreachable;
        return;
    }
    const one = "{{\"character_id\":{d},\"join_time\":\"2026-12-31T20:00:00Z\",\"role\":\"squad_member\",\"role_name\":\"Squad Member\"," ++
        "\"ship_type_id\":587,\"solar_system_id\":30000142,\"squad_id\":1,\"takes_fleet_warp\":true,\"wing_id\":2}}";
    answer.body.print("[" ++ one ++ "," ++ one ++ "," ++ one ++ "]", .{ pilot_one, pilot_two, fleet_stranger }) catch unreachable;
    assert(answer.status == 200);
}

pub fn online(world: *World, request: *const Request, answer: *Answer) void {
    _ = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    var login: [20]u8 = undefined;
    var logout: [20]u8 = undefined;
    answer.body.print("{{\"online\":false,\"last_login\":\"{s}\",\"last_logout\":\"{s}\",\"logins\":12}}", .{ isoDate(world.started - 7200, &login), isoDate(world.started - 3600, &logout) }) catch unreachable;
    answer.cache_s = 60;
    answer.group = "char-location";
}

pub fn assets(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    const base: u64 = 1_000_000_000_000 + @as(u64, c.id % 1000) * 10;
    answer.body.print("[{{\"item_id\":{d},\"location_id\":{d},\"location_flag\":\"Hangar\",\"location_type\":\"station\",\"quantity\":1,\"is_singleton\":true,\"type_id\":587}}," ++
        "{{\"item_id\":{d},\"location_id\":{d},\"location_flag\":\"Hangar\",\"location_type\":\"item\",\"quantity\":5000,\"is_singleton\":false,\"type_id\":34}}]", .{ base, station_id, base + 1, structure_id }) catch unreachable;
    answer.cache_s = 3600;
    answer.pages = 1;
    answer.group = "char-asset";
}

pub fn assetNames(world: *World, request: *const Request, answer: *Answer) void {
    _ = own(world, request, answer) orelse return;
    var buffer: [500]u64 = undefined;
    const asked = ids(request.body, &buffer) orelse return refuseBody(world, request, answer);
    assert(asked.len <= buffer.len);
    answer.body.writeByte('[') catch unreachable;
    for (asked, 0..) |id, at| {
        if (at > 0) answer.body.writeByte(',') catch unreachable;
        answer.body.print("{{\"item_id\":{d},\"name\":\"Live item {d}\"}}", .{ id, at }) catch unreachable;
    }
    answer.body.writeByte(']') catch unreachable;
    answer.group = "char-asset";
}

pub fn blueprints(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    answer.body.print("[{{\"item_id\":{d},\"location_id\":{d},\"type_id\":688,\"runs\":-1,\"material_efficiency\":10,\"time_efficiency\":20,\"location_flag\":\"Hangar\",\"quantity\":-1}}]", .{ 2_000_000_000_000 + @as(u64, c.id % 1000), station_id }) catch unreachable;
    answer.cache_s = 3600;
    answer.pages = 1;
    answer.group = "char-industry";
}

pub fn structure(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.path.len > 0);
    const holder = bearer(request);
    if (holder == null or world.character(holder.?) == null) {
        world.unexpected(request, "a structure asked without a character's token");
        answer.status = 403;
        return answer.body.writeAll("{\"error\":\"forbidden\"}") catch unreachable;
    }
    if (pathId(request.path, 2) != structure_id) {
        answer.status = 404;
        world.meant += 1;
        return answer.body.writeAll("{\"error\":\"Structure not found\"}") catch unreachable;
    }
    answer.body.print("{{\"name\":\"Live Keepstar\",\"solar_system_id\":{d},\"owner_id\":{d},\"type_id\":35834}}", .{ system_id, corp_one }) catch unreachable;
    answer.cache_s = 3600;
}

pub fn prices(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    assert(world.started > 0);
    answer.body.writeAll("[{\"type_id\":34,\"average_price\":5.1,\"adjusted_price\":4.9},{\"type_id\":587,\"average_price\":512000.5,\"adjusted_price\":498000}]") catch unreachable;
    answer.cache_s = 3600;
}

pub fn systems(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    assert(world.started > 0);
    answer.body.print("[{{\"solar_system_id\":{d},\"cost_indices\":[{{\"activity\":\"manufacturing\",\"cost_index\":0.05}},{{\"activity\":\"reaction\",\"cost_index\":0.01}}]}}]", .{system_id}) catch unreachable;
    answer.cache_s = 3600;
}

pub fn planets(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    var update: [20]u8 = undefined;
    answer.body.print("[{{\"planet_id\":{d},\"planet_type\":\"plasma\",\"solar_system_id\":{d},\"upgrade_level\":4,\"last_update\":\"{s}\",\"num_pins\":2,\"owner_id\":{d}}}]", .{ planet_id, system_id, isoDate(@max(c.colony_update, world.started - 3600), &update), c.id }) catch unreachable;
    answer.cache_s = 600;
    answer.group = "char-industry";
}

pub fn planet(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    if (pathId(request.path, 3) != planet_id) {
        answer.status = 404;
        world.meant += 1;
        return answer.body.writeAll("{\"error\":\"Colony not found\"}") catch unreachable;
    }
    assert(c.extractor_end > 0);
    var expiry: [20]u8 = undefined;
    var cycle: [20]u8 = undefined;
    answer.body.print("{{\"pins\":[{{\"pin_id\":1,\"type_id\":2848,\"expiry_time\":\"{s}\",\"last_cycle_start\":\"{s}\",\"extractor_details\":{{\"product_type_id\":2268,\"cycle_time\":1800,\"qty_per_cycle\":5000,\"heads\":[]}}}}," ++
        "{{\"pin_id\":2,\"type_id\":2470,\"schematic_id\":121}}],\"links\":[],\"routes\":[]}}", .{ isoDate(c.extractor_end, &expiry), isoDate(world.started - 1800, &cycle) }) catch unreachable;
    answer.cache_s = 600;
    answer.group = "char-industry";
}

pub fn ownContracts(world: *World, request: *const Request, answer: *Answer) void {
    const c = own(world, request, answer) orelse return;
    assert(answer.status == 200);
    contractPage(world, false, c.id, 1, answer);
    answer.group = "char-contract";
}

/// A corporation's contracts, for a token whose character is in it; 403 otherwise, which
/// the stand-in means only for the corporation that character left.
pub fn corpContracts(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.path.len > 0);
    const corp = pathId(request.path, 1);
    const holder = world.character(bearer(request) orelse 0);
    const index = World.corpIndex(corp);
    if (holder == null or index == null or holder.?.corp != corp) {
        if (holder != null and holder.?.left == corp) world.meant += 1 else world.unexpected(request, "a corporation the token's character isn't in");
        answer.status = 403;
        return answer.body.writeAll("{\"error\":\"Character is not in the corporation\"}") catch unreachable;
    }
    const page = pageOf(request.query);
    const pages = world.pages[index.?];
    if (page == 0 or page > pages) {
        world.meant += 1;
        answer.status = 404;
        return answer.body.writeAll("{\"error\":\"Requested page does not exist!\"}") catch unreachable;
    }
    contractPage(world, true, @intCast(corp), page, answer);
    answer.pages = pages;
    answer.group = "corp-contract";
}

pub const project_id = "6f1e2d3c-4b5a-4978-8796-a5b4c3d2e1f0";
pub const project_name = "Mine ore";
pub const project_desired: u64 = 100;

/// The character a corporation route names, when the request's token is one of its
/// members'; otherwise a 403 (meant for a character that just left it) and null.
fn member(world: *World, request: *const Request, answer: *Answer) ?u32 {
    assert(request.path.len > 0);
    const corp = pathId(request.path, 1);
    const holder = world.character(bearer(request) orelse 0);
    if (holder != null and holder.?.corp == corp) return @intCast(corp);
    if (holder != null and holder.?.left == corp) world.meant += 1 else world.unexpected(request, "a corporation the token's character isn't in");
    answer.status = 403;
    answer.body.writeAll("{\"error\":\"Character is not in the corporation\"}") catch unreachable;
    return null;
}

fn writeProject(world: *const World, answer: *Answer, details: bool) void {
    assert(world.project_changed > 0);
    var changed: [20]u8 = undefined;
    var expires: [20]u8 = undefined;
    answer.body.print("{{\"id\":\"{s}\",\"name\":\"{s}\",\"state\":\"Active\",\"progress\":{{\"current\":{d},\"desired\":{d}}}," ++
        "\"reward\":{{\"initial\":12500000,\"remaining\":12500000}},\"last_modified\":\"{s}\",\"configuration\":{{\"manual\":{{}}}}", .{
        project_id, project_name, world.project_current, project_desired, isoDate(world.started, &changed),
    }) catch unreachable;
    if (details) answer.body.print(",\"creator\":{{\"id\":{d},\"name\":\"Pilot\"}},\"details\":{{\"career\":\"Industrialist\",\"created\":\"{s}\"," ++
        "\"description\":\"\",\"expires\":\"{s}\"}}", .{ pilot_one, isoDate(world.started, &changed), isoDate(world.started + 30 * 3600, &expires) }) catch unreachable;
    answer.body.writeByte('}') catch unreachable;
}

/// GET /corporations/{id}/projects, as the spec says: from the cursor after=, the
/// projects changed since, and the cursor of the last; the first corporation holds one
/// project, every other none.
pub fn corpProjects(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.path.len > 0);
    const corp = member(world, request, answer) orelse return;
    if (std.mem.find(u8, request.query, "limit=100") == null or std.mem.find(u8, request.query, "state=All") == null) {
        world.unexpected(request, "a projects list asked for without limit=100 and state=All");
    }
    const at = std.mem.find(u8, request.query, "after=") orelse return world.unexpected(request, "a projects list asked for without a cursor");
    var end = at + "after=".len;
    while (end < request.query.len and request.query[end] != '&') end += 1;
    const after = std.fmt.parseInt(u32, request.query[at + "after=".len .. end], 10) catch {
        world.unexpected(request, "a cursor the stand-in never gave");
        answer.status = 400;
        return answer.body.writeAll("{\"error\":\"Invalid cursor\"}") catch unreachable;
    };
    answer.cache_s = 300;
    answer.group = "corp-project";
    answer.body.writeAll("{\"projects\":[") catch unreachable;
    const changed = if (corp == corp_one) world.project_changed else 0;
    if (changed > after) writeProject(world, answer, false);
    answer.body.print("],\"cursor\":{{\"after\":\"{d}\",\"before\":\"0\"}}}}", .{@max(after, changed)}) catch unreachable;
}

/// GET /corporations/{id}/projects/{project_id}: the one project's details, or a 404.
pub fn corpProject(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.path.len > 0);
    const corp = member(world, request, answer) orelse return;
    answer.group = "corp-project";
    if (corp != corp_one or world.project_changed == 0 or !std.mem.endsWith(u8, request.path, "/" ++ project_id)) {
        world.unexpected(request, "a project the stand-in never listed");
        answer.status = 404;
        return answer.body.writeAll("{\"error\":\"Project not found\"}") catch unreachable;
    }
    answer.cache_s = 300;
    writeProject(world, answer, true);
}

fn pageOf(query: []const u8) u16 {
    assert(query.len < stand_in.request_size_max);
    const at = std.mem.find(u8, query, "page=") orelse return 1;
    var end = at + "page=".len;
    while (end < query.len and std.ascii.isDigit(query[end])) end += 1;
    return std.fmt.parseInt(u16, query[at + "page=".len .. end], 10) catch 0;
}

/// Page `page` of an owner's contracts: every one on the first, and one finished filler
/// contract on each later page of a corporation with more.
fn contractPage(world: *World, corporation: bool, owner: u32, page: u16, answer: *Answer) void {
    assert(page >= 1);
    assert(owner > 0);
    answer.cache_s = 300;
    answer.pages = 1;
    answer.body.writeByte('[') catch unreachable;
    var first = true;
    var issued: [20]u8 = undefined;
    var expires: [20]u8 = undefined;
    if (page > 1) {
        answer.body.print("{{\"contract_id\":{d},\"issuer_id\":{d},\"issuer_corporation_id\":{d},\"assignee_id\":0,\"acceptor_id\":0,\"for_corporation\":false,\"type\":\"item_exchange\",\"status\":\"finished\",\"availability\":\"public\",\"date_issued\":\"{s}\",\"date_expired\":\"{s}\",\"price\":1000}}", .{ 190_000_000 + @as(u64, page), pilot_two, corp_big, isoDate(world.started - 20 * 86_400, &issued), isoDate(world.started - 6 * 86_400, &expires) }) catch unreachable;
        first = false;
    }
    for (world.contracts[0..world.contracts_len]) |*k| {
        if (page > 1 or k.corporation != corporation or k.owner != owner) continue;
        if (!first) answer.body.writeByte(',') catch unreachable;
        first = false;
        writeContract(world, k, answer);
    }
    answer.body.writeByte(']') catch unreachable;
}

fn writeContract(world: *World, k: *const Contract, answer: *Answer) void {
    assert(k.id > 0);
    assert(k.title_len <= title_size_max);
    var issued: [20]u8 = undefined;
    var expires: [20]u8 = undefined;
    const issuer_corp: u32 = if (world.character(k.issuer)) |c| c.corp else corp_big;
    answer.body.print("{{\"contract_id\":{d},\"issuer_id\":{d},\"issuer_corporation_id\":{d},\"assignee_id\":{d},\"acceptor_id\":{d},\"for_corporation\":{},\"type\":\"{s}\",\"status\":\"{s}\",\"availability\":\"personal\",\"date_issued\":\"{s}\",\"date_expired\":\"{s}\",\"price\":12500000,", .{
        k.id, k.issuer, issuer_corp, k.assignee, k.acceptor, k.corporation and issuer_corp == k.owner, k.kind, k.status, isoDate(k.issued, &issued), isoDate(k.expires, &expires),
    }) catch unreachable;
    if (std.mem.eql(u8, k.kind, "courier")) {
        answer.body.writeAll("\"reward\":2500000,\"collateral\":0,\"volume\":1000,\"days_to_complete\":1,") catch unreachable;
        if (k.acceptor != 0) answer.body.print("\"date_accepted\":\"{s}\",", .{isoDate(k.issued, &issued)}) catch unreachable;
    }
    answer.body.writeAll("\"title\":") catch unreachable;
    std.json.Stringify.encodeJsonString(k.title[0..k.title_len], .{}, &answer.body) catch unreachable;
    answer.body.writeByte('}') catch unreachable;
}

/// The static data: down, as the check expects, so the loader logs its two warnings and
/// tries again in an hour.
pub fn staticData(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    world.meant += 1;
    answer.status = 503;
    answer.content_type = "text/plain";
    answer.body.writeAll("down for the live check") catch unreachable;
    assert(world.meant <= world.requests);
}

// Discord.

pub fn discordPost(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    // Each post is kept on a line of its own after its webhook's ID.
    const webhook = pathId(request.path, 2);
    var line: std.Io.Writer = .fixed(world.posts[world.posts_len..]);
    if (request.body.len == 0 or std.mem.findScalar(u8, request.body, '\n') != null) return refuseBody(world, request, answer);
    line.print("{d} {s}", .{ webhook, request.body }) catch return refuseBody(world, request, answer);
    if (world.posts_len + line.end + 1 > world.posts.len) return refuseBody(world, request, answer);
    world.posts_len += @intCast(line.end);
    world.posts[world.posts_len] = '\n';
    world.posts_len += 1;
    answer.status = 204;
    assert(world.posts_len <= world.posts.len);
}

// The check's own routes.

pub fn discordPosts(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    assert(world.posts_len <= world.posts.len);
    answer.content_type = "text/plain";
    answer.body.writeAll(world.posts[0..world.posts_len]) catch unreachable;
}

/// The check's changes, one a line:
///   queue <character> <unix seconds, 0 for none>     when a skill queue ends
///   extractor <character> <unix seconds>             when an extractor stops
///   corp <character> <corporation>                   a move to another corporation
///   pages <corporation> <count>                      how many pages its contracts take
///   contract <own|corp> <owner> <id> <type> <status> <issuer> <assignee> <acceptor> <issued> <expires> <title>
///                                                     a contract added, or replaced by ID; an
///                                                     accepted courier contract is due a day
///                                                     after it was issued
pub fn control(world: *World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    var lines = std.mem.splitScalar(u8, request.body, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| : (count += 1) {
        if (count == 64) return refuseBody(world, request, answer);
        if (line.len == 0) continue;
        controlLine(world, line) catch return refuseBody(world, request, answer);
    }
    answer.status = 204;
    world.requests -= 1;
}

fn controlLine(world: *World, line: []const u8) !void {
    assert(line.len > 0);
    var words = std.mem.splitScalar(u8, line, ' ');
    const verb = words.next().?;
    if (std.mem.eql(u8, verb, "contract")) return controlContract(world, line);
    const id = try std.fmt.parseInt(u64, words.next() orelse return error.Malformed, 10);
    const value = try std.fmt.parseInt(u64, words.next() orelse return error.Malformed, 10);
    if (std.mem.eql(u8, verb, "project")) {
        if (id != corp_one or value > project_desired) return error.Malformed;
        world.project_current = value;
        world.project_changed += 1;
        return;
    }
    if (std.mem.eql(u8, verb, "pages")) {
        world.pages[World.corpIndex(id) orelse return error.Malformed] = std.math.cast(@TypeOf(world.pages[0]), value) orelse return error.Malformed;
        return;
    }
    const c = world.character(id) orelse return error.Malformed;
    if (std.mem.eql(u8, verb, "queue")) {
        c.queue_end = value;
    } else if (std.mem.eql(u8, verb, "job")) {
        c.job_end = value;
    } else if (std.mem.eql(u8, verb, "den")) {
        c.den_reinforced = value;
    } else if (std.mem.eql(u8, verb, "extractor")) {
        c.extractor_end = value;
        c.colony_update = world.now();
    } else if (std.mem.eql(u8, verb, "corp")) {
        c.left = c.corp;
        c.corp = std.math.cast(@TypeOf(c.corp), value) orelse return error.Malformed;
    } else return error.Malformed;
    assert(c.id == id);
}

fn controlContract(world: *World, line: []const u8) !void {
    assert(std.mem.startsWith(u8, line, "contract "));
    var words = std.mem.splitScalar(u8, line["contract ".len..], ' ');
    const scope = words.next() orelse return error.Malformed;
    var k: Contract = undefined;
    k.corporation = std.mem.eql(u8, scope, "corp");
    k.owner = try std.fmt.parseInt(u32, words.next() orelse return error.Malformed, 10);
    k.id = try std.fmt.parseInt(u64, words.next() orelse return error.Malformed, 10);
    k.kind = try known(words.next() orelse return error.Malformed, &.{ "item_exchange", "courier", "auction" });
    k.status = try known(words.next() orelse return error.Malformed, &.{ "outstanding", "in_progress", "finished", "rejected", "failed", "deleted" });
    k.issuer = try std.fmt.parseInt(u32, words.next() orelse return error.Malformed, 10);
    k.assignee = try std.fmt.parseInt(u32, words.next() orelse return error.Malformed, 10);
    k.acceptor = try std.fmt.parseInt(u32, words.next() orelse return error.Malformed, 10);
    k.issued = try std.fmt.parseInt(u64, words.next() orelse return error.Malformed, 10);
    k.expires = try std.fmt.parseInt(u64, words.next() orelse return error.Malformed, 10);
    const title = words.rest();
    if (title.len > title_size_max) return error.Malformed;
    @memcpy(k.title[0..title.len], title);
    k.title_len = @intCast(title.len);
    for (world.contracts[0..world.contracts_len]) |*held| {
        if (held.id == k.id) {
            held.* = k;
            return;
        }
    }
    if (world.contracts_len == contracts_max) return error.Malformed;
    world.contracts[world.contracts_len] = k;
    world.contracts_len += 1;
}

/// The one of `names` that `word` is, as a slice that outlives the request.
fn known(word: []const u8, comptime list: []const []const u8) ![]const u8 {
    assert(list.len > 0);
    inline for (list) |name| if (std.mem.eql(u8, word, name)) return name;
    return error.Malformed;
}

test "dates print as ESI prints them" {
    var iso: [20]u8 = undefined;
    var imf: [29]u8 = undefined;
    try std.testing.expectEqualStrings("2026-12-27T04:00:00Z", isoDate(1798344000, &iso));
    try std.testing.expectEqualStrings("Sun, 27 Dec 2026 04:00:00 GMT", imfDate(1798344000, &imf));
    try std.testing.expectEqualStrings("2024-02-29T23:59:59Z", isoDate(1709251199, &iso));
}

test "a page number reads from the query, and a bad one is 0" {
    try std.testing.expectEqual(@as(u16, 1), pageOf(""));
    try std.testing.expectEqual(@as(u16, 6), pageOf("datasource=tranquility&page=6"));
    try std.testing.expectEqual(@as(u16, 0), pageOf("page=x"));
}

test "the check's commands change the world, and a malformed one changes nothing" {
    const world = try std.testing.allocator.create(World);
    defer std.testing.allocator.destroy(world);
    const modulus: [512]u8 = @splat('a');
    try init(world, 1_800_000_000, &modulus);
    try controlLine(world, "queue 2112000001 1800003600");
    try std.testing.expectEqual(@as(u64, 1_800_003_600), world.character(pilot_one).?.queue_end);
    try controlLine(world, "corp 2112000002 98000002");
    try std.testing.expectEqual(corp_one, world.character(pilot_two).?.left);
    try controlLine(world, "contract own 2112000001 7 courier in_progress 2112000099 2112000001 2112000001 1 2 a b");
    try std.testing.expectEqualStrings("a b", world.contracts[0].title[0..world.contracts[0].title_len]);
    try controlLine(world, "contract own 2112000001 7 item_exchange finished 2112000099 2112000001 0 1 2 c");
    try std.testing.expectEqual(@as(u32, 1), world.contracts_len);
    try std.testing.expectError(error.Malformed, controlLine(world, "contract own 1 8 barter finished 1 1 0 1 2 x"));
    try std.testing.expectError(error.Malformed, controlLine(world, "queue 99 1"));
    try std.testing.expectEqual(@as(u32, 1), world.contracts_len);
}
