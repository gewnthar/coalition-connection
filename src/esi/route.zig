//! ESI routes (roadmap core 22): a compile-time table, and the request bytes for one.
//!
//! A path is built only from the table and checked numbers, so no input can name another
//! path or add a header: a subject ID is 1 to 2^31 - 1 (ESI's IDs are 32-bit signed), a
//! page is 1 to `esi_pages_max`, an access token holds only base64url characters and
//! dots, and a structure ID is 1 to 2^63 - 1. ESI dropped most static-data /universe routes
//! at compatibility date 2026-11-19; POST /universe/names, which turns up to 1,000 IDs into
//! names, is kept here, and GET /universe/structures/{structure_id}, which tells a character
//! that may dock there a player structure's name. Paths are written as ESI's current
//! published spec writes them, with no slash at the end.
//!
//! Limits (src/constants.zig):
//!   esi_request_size_max, esi_access_token_size_max, esi_affiliation_ids_max,
//!   esi_pages_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

pub const request_size_max = constants.esi_request_size_max;
pub const token_size_max = constants.esi_access_token_size_max;
pub const ids_max = constants.esi_affiliation_ids_max;
pub const pages_max = constants.esi_pages_max;
pub const etag_size_max = constants.esi_etag_size_max;
pub const items_max = constants.inventory_names_ids_max;

/// The largest ID ESI takes: its IDs are 32-bit signed.
pub const id_max: u32 = std.math.maxInt(i32);
/// The largest item ID: items' IDs are 64-bit signed.
pub const item_id_max: u64 = std.math.maxInt(i64);

pub const Method = enum(u8) { get, post };

/// What a route's path names: nothing, the character (`Params.subject`), a structure
/// (`Params.structure`), read with the token of character `Params.subject`, or one of the
/// character's colonies: its ID, then `after`, then the planet's (`Params.planet`).
/// A `.project` route names the corporation (`Params.subject`), then `after`, then the
/// project's UUID (`Params.project`). A `.den` route names the character, then `after`,
/// then the den's item ID (`Params.structure`); an `.operation` route the character, then
/// `after`, then the operation's UUID (`Params.project`). A `.fleet` route names the fleet
/// (`Params.structure`, as ESI's fleet IDs are 64-bit), then `after`, read with the token of
/// character `Params.subject`.
pub const Subject = enum(u8) { none, character, structure, colony, corporation, project, den, operation, fleet };

pub const Info = struct {
    method: Method,
    /// The path up to the subject's ID, or the whole path when there is none.
    before: []const u8,
    /// The path after the subject's ID.
    after: []const u8,
    subject: Subject,
    /// The caller's access token is sent; without it, the route is public.
    token: bool,
    /// The route takes a page number.
    paged: bool,
    /// The route takes a body of IDs.
    body: bool,
    /// The body holds item IDs (`Params.items`), not 32-bit IDs.
    items: bool = false,
    /// The route takes a cursor (`Params.cursor`) and is asked for its longest page of
    /// every state: `?after=<cursor>&limit=<projects_page_rows_max>&state=All`.
    cursor: bool = false,
};

pub const Route = enum(u8) {
    affiliation,
    skills,
    skillqueue,
    location,
    ship,
    wallet,
    wallet_journal,
    names,
    online,
    assets,
    blueprints,
    asset_names,
    /// GET /universe/structures/{structure_id}: a player structure's name and system, for
    /// a character with docking access (esi-universe.read_structures.v1); a 403 otherwise.
    structure,
    /// GET /markets/prices: every type's average and adjusted price. Public.
    market_prices,
    /// GET /industry/systems: every solar system's cost index for each activity. Public.
    industry_systems,
    /// GET /characters/{character_id}/planets: the character's colonies
    /// (esi-planets.manage_planets.v1).
    planets,
    /// GET /characters/{character_id}/planets/{planet_id}: one colony's pins, links and
    /// routes (esi-planets.manage_planets.v1).
    colony,
    /// GET /characters/{character_id}/contracts: what the character issued, accepted or
    /// was made out (esi-contracts.read_character_contracts.v1). Paged.
    character_contracts,
    /// GET /corporations/{corporation_id}/contracts: the same for a corporation, with a
    /// member's token (esi-contracts.read_corporation_contracts.v1). Paged.
    corporation_contracts,
    /// GET /corporations/{corporation_id}/projects: a corporation's projects, with a
    /// member's token (esi-corporations.read_projects.v1). Cursor-paged.
    corporation_projects,
    /// GET /corporations/{corporation_id}/projects/{project_id}: one project's details,
    /// its end among them (esi-corporations.read_projects.v1).
    corporation_project,
    /// GET /characters/{character_id}/industry/jobs: the character's running jobs and those
    /// done but not delivered (esi-industry.read_character_jobs.v1). Not paged.
    industry_jobs,
    /// GET /characters/{character_id}/structures/mercenary-dens: the character's mercenary
    /// dens (esi-structures.read_character.v1). Not paged.
    dens,
    /// GET /characters/{character_id}/structures/mercenary-dens/{mercenary_den_id}: one
    /// den's state, skyhook, infomorphs and evolution (esi-structures.read_character.v1).
    den,
    /// GET /characters/{character_id}/mercenary-tactical-operations: the operations the
    /// character's dens offer (esi-activities.read_character.v1). Not paged.
    den_operations,
    /// GET /characters/{character_id}/mercenary-tactical-operations/{operation_id}: one
    /// operation's dungeon, expiry and state (esi-activities.read_character.v1).
    den_operation,
    /// GET /characters/{character_id}/attributes: charisma, intelligence, memory,
    /// perception and willpower (esi-skills.read_skills.v1). Not paged.
    attributes,
    /// GET /characters/{character_id}/fleet: the fleet the character is in and its boss
    /// (esi-fleets.read_fleet.v1). A 404 when it is in none.
    fleet,
    /// GET /fleets/{fleet_id}/members: every member of the fleet, asked with the boss's
    /// token (esi-fleets.read_fleet.v1). Not paged.
    fleet_members,

    pub fn info(route: Route) Info {
        return switch (route) {
            .affiliation => .{ .method = .post, .before = "/characters/affiliation", .after = "", .subject = .none, .token = false, .paged = false, .body = true },
            .skills => character("/skills", false),
            .skillqueue => character("/skillqueue", false),
            .location => character("/location", false),
            .ship => character("/ship", false),
            .wallet => character("/wallet", false),
            .wallet_journal => character("/wallet/journal", true),
            .names => .{ .method = .post, .before = "/universe/names", .after = "", .subject = .none, .token = false, .paged = false, .body = true },
            .online => character("/online", false),
            .assets => character("/assets", true),
            .blueprints => character("/blueprints", true),
            .asset_names => .{ .method = .post, .before = "/characters/", .after = "/assets/names", .subject = .character, .token = true, .paged = false, .body = true, .items = true },
            .structure => .{ .method = .get, .before = "/universe/structures/", .after = "", .subject = .structure, .token = true, .paged = false, .body = false },
            .market_prices => public("/markets/prices"),
            .industry_systems => public("/industry/systems"),
            .planets => character("/planets", false),
            .colony => .{ .method = .get, .before = "/characters/", .after = "/planets/", .subject = .colony, .token = true, .paged = false, .body = false },
            .character_contracts => character("/contracts", true),
            .corporation_contracts => .{ .method = .get, .before = "/corporations/", .after = "/contracts", .subject = .corporation, .token = true, .paged = true, .body = false },
            .corporation_projects => .{ .method = .get, .before = "/corporations/", .after = "/projects", .subject = .corporation, .token = true, .paged = false, .body = false, .cursor = true },
            .corporation_project => .{ .method = .get, .before = "/corporations/", .after = "/projects/", .subject = .project, .token = true, .paged = false, .body = false },
            .industry_jobs => character("/industry/jobs", false),
            .dens => character("/structures/mercenary-dens", false),
            .den => .{ .method = .get, .before = "/characters/", .after = "/structures/mercenary-dens/", .subject = .den, .token = true, .paged = false, .body = false },
            .den_operations => character("/mercenary-tactical-operations", false),
            .den_operation => .{ .method = .get, .before = "/characters/", .after = "/mercenary-tactical-operations/", .subject = .operation, .token = true, .paged = false, .body = false },
            .attributes => character("/attributes", false),
            .fleet => character("/fleet", false),
            .fleet_members => .{ .method = .get, .before = "/fleets/", .after = "/members", .subject = .fleet, .token = true, .paged = false, .body = false },
        };
    }
};

fn public(path: []const u8) Info {
    return .{ .method = .get, .before = path, .after = "", .subject = .none, .token = false, .paged = false, .body = false };
}

fn character(after: []const u8, paged: bool) Info {
    return .{ .method = .get, .before = "/characters/", .after = after, .subject = .character, .token = true, .paged = paged, .body = false };
}

pub const ParamError = error{
    /// A route that needs a token got none.
    TokenMissing,
    /// A public route got a token.
    TokenUnexpected,
    /// The token is empty, too long, or holds a character a JWT never does.
    TokenInvalid,
    /// The subject's, structure's or planet's ID is out of range, or given to a route
    /// without one.
    SubjectInvalid,
    /// The page is out of range, or given to a route that isn't paged.
    PageInvalid,
    /// The cursor is empty, too long, or holds a byte outside visible ASCII, or is given
    /// to a route without one, or missing from a route with one.
    CursorInvalid,
    /// The body's IDs are missing, too many or out of range, or given to a route without
    /// a body, or of the other kind than the route's.
    IdsInvalid,
    /// The stored ETag is empty, too long, or holds a byte outside visible ASCII, or is
    /// given to a route with a body.
    EtagInvalid,
};

/// What a caller asks for, before it is checked.
pub const Params = struct {
    route: Route,
    subject: u32 = 0,
    /// The structure a `.structure` route's path names.
    structure: u64 = 0,
    /// The planet a `.colony` route's path names.
    planet: u32 = 0,
    page: u16 = 0,
    ids: []const u32 = &.{},
    /// Item IDs, for a route whose body holds them.
    items: []const u64 = &.{},
    token: ?[]const u8 = null,
    /// The ETag the caller stored from its last read, sent as If-None-Match.
    etag: ?[]const u8 = null,
    /// The cursor a `.cursor` route reads after, as ESI gave it ("0" for the start).
    cursor: ?[]const u8 = null,
    /// The project a `.project` route's path names: a UUID in its 36-character form.
    project: ?*const [uuid_size]u8 = null,
};

/// Characters of a UUID written out: 32 hex digits and four dashes.
pub const uuid_size: u32 = 36;
pub const cursor_size_max = constants.projects_cursor_size_max;

/// Checks every number, the token and the ETag against the route's row, in the order of
/// the error set: token, subject, page, cursor, IDs, ETag.
pub fn check(params: Params) ParamError!void {
    const row = params.route.info();
    assert(row.before.len > 0);
    assert(!(row.body and row.paged));
    assert(row.body or !row.items);
    if (params.token) |token| {
        if (!row.token) return error.TokenUnexpected;
        if (!tokenValid(token)) return error.TokenInvalid;
    } else if (row.token) return error.TokenMissing;
    const wants_subject = row.subject != .none;
    if (wants_subject != (params.subject != 0) or params.subject > id_max) return error.SubjectInvalid;
    if ((row.subject == .structure or row.subject == .den or row.subject == .fleet) != (params.structure != 0) or params.structure > item_id_max) return error.SubjectInvalid;
    if ((row.subject == .colony) != (params.planet != 0) or params.planet > id_max) return error.SubjectInvalid;
    if (row.paged != (params.page != 0) or params.page > pages_max) return error.PageInvalid;
    if ((row.subject == .project or row.subject == .operation) != (params.project != null)) return error.SubjectInvalid;
    if (params.project) |project| if (!uuidValid(project)) return error.SubjectInvalid;
    if (row.cursor != (params.cursor != null)) return error.CursorInvalid;
    if (params.cursor) |cursor| if (!cursorValid(cursor)) return error.CursorInvalid;
    if ((row.body and !row.items) != (params.ids.len != 0) or params.ids.len > ids_max) return error.IdsInvalid;
    if ((row.body and row.items) != (params.items.len != 0) or params.items.len > items_max) return error.IdsInvalid;
    for (params.ids) |id| {
        if (id == 0 or id > id_max) return error.IdsInvalid;
    }
    for (params.items) |item| {
        if (item == 0 or item > item_id_max) return error.IdsInvalid;
    }
    if (params.etag) |etag| {
        if (row.body or !etagValid(etag)) return error.EtagInvalid;
    }
}

/// An ETag goes into a header line as it is, so it may hold no space, CR, LF or other
/// control byte: only visible ASCII, which covers quotes and the weak prefix W/.
pub fn etagValid(etag: []const u8) bool {
    if (etag.len == 0 or etag.len > etag_size_max) return false;
    for (etag) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    return true;
}

comptime {
    assert(token_size_max > 0);
}

/// A UUID in its written form: lowercase or uppercase hex digits, dashes at 8, 13, 18, 23.
pub fn uuidValid(text: *const [uuid_size]u8) bool {
    for (text, 0..) |byte, at| {
        const dash = at == 8 or at == 13 or at == 18 or at == 23;
        if (dash != (byte == '-')) return false;
        if (!dash and !std.ascii.isHex(byte)) return false;
    }
    assert(text[8] == '-' and text[23] == '-');
    assert(text[13] == '-' and text[18] == '-');
    return true;
}

/// A cursor goes into the query percent-encoded, so any visible ASCII is safe; nothing
/// else is taken.
pub fn cursorValid(cursor: []const u8) bool {
    if (cursor.len == 0 or cursor.len > cursor_size_max) return false;
    for (cursor) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    assert(cursor.len >= 1);
    assert(cursor[0] != ' ');
    return true;
}

fn upperHex(nibble: u8) u8 {
    assert(nibble < 16);
    const result: u8 = if (nibble < 10) '0' + nibble else 'A' + nibble - 10;
    assert(std.ascii.isHex(result));
    return result;
}

fn unreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~';
}

fn tokenValid(token: []const u8) bool {
    if (token.len == 0 or token.len > token_size_max) return false;
    for (token) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.';
        if (!ok) return false;
    }
    return true;
}

const host_line = "Host: esi.evetech.net\r\n";
const fixed_headers = host_line ++
    "User-Agent: " ++ constants.esi_user_agent ++ "\r\n" ++
    "X-Compatibility-Date: " ++ constants.esi_compatibility_date ++ "\r\n" ++
    "Accept: application/json\r\n";
const auth_prefix = "Authorization: Bearer ";
const etag_prefix = "If-None-Match: ";
const body_headers = "Content-Type: application/json\r\nContent-Length: ";
const closing = "Connection: close\r\n\r\n";
const page_prefix = "?page=";
const cursor_prefix = "?after=";
const cursor_suffix = std.fmt.comptimePrint("&limit={d}&state=All", .{constants.projects_page_rows_max});
/// Ten digits hold any ID up to `id_max`.
const id_digits_max: u32 = 10;
/// Nineteen digits hold any item ID up to `item_id_max`.
const item_digits_max: u32 = 19;

/// The longest request any route can make, worked out from the table.
const worst_case: u32 = blk: {
    var longest_path: u32 = 0;
    for (std.enums.values(Route)) |route| {
        const row = route.info();
        const path = row.before.len + row.after.len + item_digits_max + id_digits_max + page_prefix.len + 5 + uuid_size +
            cursor_prefix.len + 3 * cursor_size_max + cursor_suffix.len;
        longest_path = @max(longest_path, path);
    }
    const line = "POST ".len + longest_path + " HTTP/1.1\r\n".len;
    const auth = auth_prefix.len + token_size_max + 2;
    const etag = etag_prefix.len + etag_size_max + 2;
    const body = 2 + @max(ids_max * (id_digits_max + 1), items_max * (item_digits_max + 1));
    const length = body_headers.len + id_digits_max + 2;
    break :blk line + fixed_headers.len + auth + etag + length + closing.len + body;
};

comptime {
    assert(worst_case <= request_size_max);
    assert(ids_max <= std.math.maxInt(u16));
}

/// Writes the request for checked `params` into `buffer`; returns its length.
pub fn write(buffer: *[request_size_max]u8, params: Params) u32 {
    assert(if (check(params)) |_| true else |_| false);
    const row = params.route.info();
    var w: Writer = .{ .buffer = buffer };
    w.text(if (row.method == .post) "POST " else "GET ");
    w.text(row.before);
    switch (row.subject) {
        .none => {},
        .character, .colony, .corporation, .project, .den, .operation => w.number(params.subject),
        .structure, .fleet => w.number(params.structure),
    }
    w.text(row.after);
    if (row.subject == .colony) w.number(params.planet);
    if (row.subject == .den) w.number(params.structure);
    if (params.project) |project| w.text(project);
    if (params.cursor) |cursor| {
        w.text(cursor_prefix);
        w.escaped(cursor);
        w.text(cursor_suffix);
    }
    if (row.paged) {
        w.text(page_prefix);
        w.number(params.page);
    }
    w.text(" HTTP/1.1\r\n");
    w.text(fixed_headers);
    if (params.token) |token| {
        w.text(auth_prefix);
        w.text(token);
        w.text("\r\n");
    }
    if (params.etag) |etag| {
        w.text(etag_prefix);
        w.text(etag);
        w.text("\r\n");
    }
    if (row.body) {
        w.text(body_headers);
        w.number(if (row.items) bodyLength(u64, params.items) else bodyLength(u32, params.ids));
        w.text("\r\n");
    }
    w.text(closing);
    if (row.body) {
        if (row.items) writeBody(u64, &w, params.items) else writeBody(u32, &w, params.ids);
    }
    assert(w.at <= worst_case);
    return w.at;
}

fn bodyLength(comptime Id: type, ids: []const Id) u32 {
    assert(ids.len > 0);
    assert(ids.len <= ids_max);
    var length: u32 = 2 + @as(u32, @intCast(ids.len)) - 1;
    for (ids) |id| length += digits(id);
    return length;
}

fn writeBody(comptime Id: type, w: *Writer, ids: []const Id) void {
    assert(ids.len > 0);
    const start = w.at;
    w.text("[");
    for (ids, 0..) |id, index| {
        if (index > 0) w.text(",");
        w.number(id);
    }
    w.text("]");
    assert(w.at - start == bodyLength(Id, ids));
}

fn digits(value: u64) u32 {
    var count: u32 = 1;
    var rest = value / 10;
    while (rest > 0) : (rest /= 10) count += 1;
    assert(count <= item_digits_max);
    assert(count == item_digits_max or value < std.math.pow(u64, 10, count));
    return count;
}

const Writer = struct {
    buffer: *[request_size_max]u8,
    at: u32 = 0,

    fn text(w: *Writer, bytes: []const u8) void {
        assert(w.at <= request_size_max);
        assert(bytes.len <= request_size_max - w.at);
        @memcpy(w.buffer[w.at..][0..bytes.len], bytes);
        w.at += @intCast(bytes.len);
    }

    /// Writes `bytes` with every byte but the unreserved ones as %XX.
    fn escaped(w: *Writer, bytes: []const u8) void {
        assert(bytes.len <= cursor_size_max);
        assert(3 * bytes.len <= request_size_max - w.at);
        const start = w.at;
        for (bytes) |byte| {
            if (unreserved(byte)) {
                w.buffer[w.at] = byte;
                w.at += 1;
            } else {
                w.buffer[w.at..][0..3].* = .{ '%', upperHex(byte >> 4), upperHex(byte & 0xf) };
                w.at += 3;
            }
        }
        assert(w.at - start >= bytes.len);
    }

    fn number(w: *Writer, value: u64) void {
        const count = digits(value);
        assert(count <= request_size_max - w.at);
        var rest = value;
        var index: u32 = count;
        while (index > 0) : (index -= 1) {
            w.buffer[w.at + index - 1] = '0' + @as(u8, @intCast(rest % 10));
            rest /= 10;
        }
        assert(rest == 0);
        w.at += count;
    }
};

const testing = std.testing;

fn expectWrite(params: Params, expected: []const u8) !void {
    const static = struct {
        var buffer: [request_size_max]u8 = undefined;
    };
    const length = write(&static.buffer, params);
    try testing.expectEqualStrings(expected, static.buffer[0..length]);
}

test "route: no path ends in a slash" {
    for (std.enums.values(Route)) |r| {
        const row = r.info();
        // A structure's or planet's ID ends its path.
        if (row.subject == .structure or row.subject == .colony or row.subject == .project or row.subject == .den or row.subject == .operation) {
            try testing.expect(row.after.len == 0 or row.after[row.after.len - 1] == '/');
            continue;
        }
        const tail = if (row.after.len > 0) row.after else row.before;
        try testing.expect(tail[tail.len - 1] != '/');
        try testing.expect(row.before[0] == '/');
    }
}

test "route: assets and blueprints page, and names go as item IDs in a body" {
    try expectWrite(.{ .route = .assets, .subject = 7, .page = 3, .token = "t" }, "GET /characters/7/assets?page=3 HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try expectWrite(.{ .route = .blueprints, .subject = 7, .page = 1, .token = "t" }, "GET /characters/7/blueprints?page=1 HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    const items = [_]u64{ 1_000_000_000_001, item_id_max };
    try expectWrite(.{ .route = .asset_names, .subject = 7, .items = &items, .token = "t" }, "POST /characters/7/assets/names HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ body_headers ++ "35\r\n" ++ closing ++ "[1000000000001,9223372036854775807]");
    try testing.expectError(error.IdsInvalid, check(.{ .route = .asset_names, .subject = 7, .ids = &.{1}, .token = "t" }));
    try testing.expectError(error.IdsInvalid, check(.{ .route = .asset_names, .subject = 7, .items = &.{0}, .token = "t" }));
    try testing.expectError(error.IdsInvalid, check(.{ .route = .asset_names, .subject = 7, .items = &.{item_id_max + 1}, .token = "t" }));
    try testing.expectError(error.IdsInvalid, check(.{ .route = .names, .items = &.{1} }));
    try testing.expectError(error.IdsInvalid, check(.{ .route = .asset_names, .subject = 7, .token = "t" }));
    const too_many: [items_max + 1]u64 = @splat(1);
    try testing.expectError(error.IdsInvalid, check(.{ .route = .asset_names, .subject = 7, .items = &too_many, .token = "t" }));
    try testing.expectError(error.PageInvalid, check(.{ .route = .assets, .subject = 7, .token = "t" }));
}

test "route: contracts page, a corporation's by its ID with a member's token" {
    try expectWrite(.{ .route = .character_contracts, .subject = 7, .page = 2, .token = "t" }, "GET /characters/7/contracts?page=2 HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try expectWrite(.{ .route = .corporation_contracts, .subject = 98_000_001, .page = 1, .token = "t" }, "GET /corporations/98000001/contracts?page=1 HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try testing.expectError(error.TokenMissing, check(.{ .route = .corporation_contracts, .subject = 98_000_001, .page = 1 }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .corporation_contracts, .page = 1, .token = "t" }));
    try testing.expectError(error.PageInvalid, check(.{ .route = .character_contracts, .subject = 7, .token = "t" }));
}

test "route: projects take a cursor, escaped, and one project its UUID" {
    try expectWrite(.{ .route = .corporation_projects, .subject = 98_000_001, .cursor = "0", .token = "t" }, "GET /corporations/98000001/projects?after=0&limit=100&state=All HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try expectWrite(.{ .route = .corporation_projects, .subject = 98_000_001, .cursor = "a+b/c=&d", .token = "t" }, "GET /corporations/98000001/projects?after=a%2Bb%2Fc%3D%26d&limit=100&state=All HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    const uuid = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0";
    try expectWrite(.{ .route = .corporation_project, .subject = 98_000_001, .project = uuid, .token = "t" }, "GET /corporations/98000001/projects/" ++ uuid ++ " HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try testing.expectError(error.CursorInvalid, check(.{ .route = .corporation_projects, .subject = 1, .token = "t" }));
    try testing.expectError(error.CursorInvalid, check(.{ .route = .corporation_projects, .subject = 1, .cursor = "", .token = "t" }));
    try testing.expectError(error.CursorInvalid, check(.{ .route = .corporation_projects, .subject = 1, .cursor = "a b", .token = "t" }));
    try testing.expectError(error.CursorInvalid, check(.{ .route = .corporation_projects, .subject = 1, .cursor = &too_long_cursor, .token = "t" }));
    try testing.expectError(error.CursorInvalid, check(.{ .route = .corporation_contracts, .subject = 1, .page = 1, .cursor = "0", .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .corporation_project, .subject = 1, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .corporation_project, .subject = 1, .project = "0f1e2d3c-4b5a-6978-8796_a5b4c3d2e1f0", .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .corporation_project, .subject = 1, .project = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1fg", .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .corporation_projects, .subject = 1, .cursor = "0", .project = uuid, .token = "t" }));
    // The longest cursor, every byte escaped, still fits a request.
    const static = struct {
        var buffer: [request_size_max]u8 = undefined;
    };
    const longest: [cursor_size_max]u8 = @splat('%');
    const length = write(&static.buffer, .{ .route = .corporation_projects, .subject = id_max, .cursor = &longest, .token = "t" });
    try testing.expect(std.mem.find(u8, static.buffer[0..length], "%25%25") != null);
}

test "route: a colony's path names the character, then the planet" {
    try expectWrite(.{ .route = .colony, .subject = 7, .planet = 40_000_002, .token = "t" }, "GET /characters/7/planets/40000002 HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try expectWrite(.{ .route = .planets, .subject = id_max, .token = "t" }, "GET /characters/2147483647/planets HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .colony, .subject = 7, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .colony, .planet = 40_000_002, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .colony, .subject = 7, .planet = id_max + 1, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .planets, .subject = 7, .planet = 40_000_002, .token = "t" }));
    try testing.expectError(error.TokenMissing, check(.{ .route = .colony, .subject = 7, .planet = 40_000_002 }));
}

test "route: a den's path names the character, then the den; an operation's its UUID" {
    const uuid = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0";
    try expectWrite(.{ .route = .den, .subject = 7, .structure = 1046336290101, .token = "t" }, "GET /characters/7/structures/mercenary-dens/1046336290101 HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try expectWrite(.{ .route = .dens, .subject = 7, .token = "t" }, "GET /characters/7/structures/mercenary-dens HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try expectWrite(.{ .route = .den_operation, .subject = 7, .project = uuid, .token = "t" }, "GET /characters/7/mercenary-tactical-operations/" ++ uuid ++ " HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try expectWrite(.{ .route = .den_operations, .subject = 7, .token = "t" }, "GET /characters/7/mercenary-tactical-operations HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .den, .subject = 7, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .den, .subject = 7, .structure = item_id_max + 1, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .dens, .subject = 7, .structure = 1, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .den_operation, .subject = 7, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .den_operations, .subject = 7, .project = uuid, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .den_operation, .subject = 7, .project = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1fZ", .token = "t" }));
}

test "route: a fleet's members are asked by the fleet's 64-bit ID, with the boss's token" {
    try expectWrite(.{ .route = .fleet, .subject = 7, .token = "t" }, "GET /characters/7/fleet HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try expectWrite(.{ .route = .fleet_members, .subject = 7, .structure = 1234567890123, .token = "t" }, "GET /fleets/1234567890123/members HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .fleet_members, .subject = 7, .structure = item_id_max + 1, .token = "t" }));
    try testing.expectError(error.TokenMissing, check(.{ .route = .fleet_members, .subject = 7, .structure = 5 }));
}

test "route: a structure's path names it, with the character's token" {
    try expectWrite(.{ .route = .structure, .subject = 7, .structure = 1035466617946, .token = "t" }, "GET /universe/structures/1035466617946 HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try expectWrite(.{ .route = .structure, .subject = id_max, .structure = item_id_max, .token = "t" }, "GET /universe/structures/9223372036854775807 HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .structure, .subject = 7, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .fleet_members, .subject = 7, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .fleet_members, .structure = 5, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .fleet, .subject = 7, .structure = 5, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .structure, .subject = 7, .structure = item_id_max + 1, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .structure, .structure = 5, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .skills, .subject = 7, .structure = 5, .token = "t" }));
    try testing.expectError(error.TokenMissing, check(.{ .route = .structure, .subject = 7, .structure = 5 }));
    try testing.expectError(error.PageInvalid, check(.{ .route = .structure, .subject = 7, .structure = 5, .page = 1, .token = "t" }));
}

test "route: a full body of the longest item IDs fits beside the longest token" {
    const static = struct {
        var buffer: [request_size_max]u8 = undefined;
        var items: [items_max]u64 = @splat(item_id_max);
        var token: [token_size_max]u8 = @splat('a');
    };
    const length = write(&static.buffer, .{ .route = .asset_names, .subject = id_max, .items = &static.items, .token = &static.token });
    try testing.expect(length <= worst_case);
    try testing.expect(std.mem.endsWith(u8, static.buffer[0..length], "9223372036854775807]"));
}

test "route: a character route builds its path, token and headers" {
    try expectWrite(.{ .route = .skills, .subject = 90000001, .token = "a.b-c_9" }, "GET /characters/90000001/skills HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer a.b-c_9\r\n" ++ closing);
    try expectWrite(.{ .route = .wallet_journal, .subject = 7, .page = 512, .token = "t" }, "GET /characters/7/wallet/journal?page=512 HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\n" ++ closing);
}

test "route: names posts its IDs with no token" {
    const ids = [_]u32{ 30000142, 60003760 };
    var buffer: [request_size_max]u8 = undefined;
    const length = write(&buffer, .{ .route = .names, .ids = &ids });
    try testing.expect(std.mem.startsWith(u8, buffer[0..length], "POST /universe/names HTTP/1.1\r\n"));
    try testing.expect(std.mem.endsWith(u8, buffer[0..length], "\r\n\r\n[30000142,60003760]"));
    try testing.expectError(error.IdsInvalid, check(.{ .route = .names }));
    try testing.expectError(error.TokenUnexpected, check(.{ .route = .names, .ids = &ids, .token = "t" }));
}

test "route: affiliation posts its IDs with no token" {
    const ids = [_]u32{ 1, 2147483647, 90 };
    const body = "[1,2147483647,90]";
    try expectWrite(.{ .route = .affiliation, .ids = &ids }, "POST /characters/affiliation HTTP/1.1\r\n" ++
        fixed_headers ++ body_headers ++ "17\r\n" ++ closing ++ body);
}

test "route: the largest request fits" {
    const static = struct {
        var ids: [ids_max]u32 = @splat(id_max);
        var token: [token_size_max]u8 = @splat('x');
        var buffer: [request_size_max]u8 = undefined;
    };
    const length = write(&static.buffer, .{ .route = .affiliation, .ids = &static.ids });
    try testing.expect(length > ids_max * 11);
    const with_token = write(&static.buffer, .{ .route = .wallet_journal, .subject = id_max, .page = pages_max, .token = &static.token });
    try testing.expect(with_token > token_size_max);
    const etag: [etag_size_max]u8 = @splat('e');
    const with_etag = write(&static.buffer, .{ .route = .wallet_journal, .subject = id_max, .page = pages_max, .token = &static.token, .etag = &etag });
    try testing.expectEqual(with_token + etag_prefix.len + etag_size_max + 2, with_etag);
}

test "route: a stored ETag goes as If-None-Match after the token" {
    try expectWrite(.{ .route = .skills, .subject = 9, .token = "t", .etag = "W/\"ab-1\"" }, "GET /characters/9/skills HTTP/1.1\r\n" ++
        fixed_headers ++ "Authorization: Bearer t\r\nIf-None-Match: W/\"ab-1\"\r\n" ++ closing);
}

test "route: a bad ETag is refused by name" {
    const long: [etag_size_max + 1]u8 = @splat('e');
    try testing.expectError(error.EtagInvalid, check(.{ .route = .ship, .subject = 1, .token = "t", .etag = "" }));
    try testing.expectError(error.EtagInvalid, check(.{ .route = .ship, .subject = 1, .token = "t", .etag = &long }));
    try testing.expectError(error.EtagInvalid, check(.{ .route = .ship, .subject = 1, .token = "t", .etag = "\"a\"\r\nX: y" }));
    try testing.expectError(error.EtagInvalid, check(.{ .route = .ship, .subject = 1, .token = "t", .etag = "\"a b\"" }));
    try testing.expectError(error.EtagInvalid, check(.{ .route = .ship, .subject = 1, .token = "t", .etag = "\"\x7f\"" }));
    try testing.expectError(error.EtagInvalid, check(.{ .route = .affiliation, .ids = &.{1}, .etag = "\"a\"" }));
    try check(.{ .route = .ship, .subject = 1, .token = "t", .etag = long[0..etag_size_max] });
    try check(.{ .route = .ship, .subject = 1, .token = "t", .etag = "!~" });
}

test "route: every bad number or token is refused by name" {
    const ids = [_]u32{5};
    try testing.expectError(error.TokenMissing, check(.{ .route = .skills, .subject = 1 }));
    try testing.expectError(error.TokenUnexpected, check(.{ .route = .affiliation, .ids = &ids, .token = "t" }));
    try testing.expectError(error.TokenInvalid, check(.{ .route = .ship, .subject = 1, .token = "" }));
    try testing.expectError(error.TokenInvalid, check(.{ .route = .ship, .subject = 1, .token = "a\r\nX: y" }));
    try testing.expectError(error.TokenInvalid, check(.{ .route = .ship, .subject = 1, .token = "a b" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .ship, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .ship, .subject = id_max + 1, .token = "t" }));
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .affiliation, .subject = 1, .ids = &ids }));
    try testing.expectError(error.PageInvalid, check(.{ .route = .wallet_journal, .subject = 1, .token = "t" }));
    try testing.expectError(error.PageInvalid, check(.{ .route = .wallet_journal, .subject = 1, .page = pages_max + 1, .token = "t" }));
    try testing.expectError(error.PageInvalid, check(.{ .route = .wallet, .subject = 1, .page = 1, .token = "t" }));
    try testing.expectError(error.IdsInvalid, check(.{ .route = .affiliation }));
    try testing.expectError(error.IdsInvalid, check(.{ .route = .affiliation, .ids = &.{ 1, 0 } }));
    try testing.expectError(error.IdsInvalid, check(.{ .route = .affiliation, .ids = &.{id_max + 1} }));
    try testing.expectError(error.IdsInvalid, check(.{ .route = .location, .subject = 1, .ids = &ids, .token = "t" }));
    const static = struct {
        var many: [ids_max + 1]u32 = @splat(1);
        var long: [token_size_max + 1]u8 = @splat('a');
    };
    try testing.expectError(error.IdsInvalid, check(.{ .route = .affiliation, .ids = &static.many }));
    try testing.expectError(error.TokenInvalid, check(.{ .route = .ship, .subject = 1, .token = &static.long }));
    try check(.{ .route = .ship, .subject = 1, .token = static.long[0..token_size_max] });
    try check(.{ .route = .affiliation, .ids = static.many[0..ids_max] });
}

test "route: checks run in the order the error set lists them" {
    // Token and subject both wrong: the token is named.
    try testing.expectError(error.TokenMissing, check(.{ .route = .skills }));
    // Subject and page both wrong: the subject is named.
    try testing.expectError(error.SubjectInvalid, check(.{ .route = .wallet_journal, .token = "t" }));
    // Page and IDs both wrong: the page is named.
    try testing.expectError(error.PageInvalid, check(.{ .route = .wallet, .subject = 1, .page = 2, .ids = &.{1}, .token = "t" }));
    // IDs and ETag both wrong: the IDs are named.
    try testing.expectError(error.IdsInvalid, check(.{ .route = .affiliation, .etag = "" }));
}

test "route: digits counts every width" {
    try testing.expectEqual(@as(u32, 1), digits(0));
    try testing.expectEqual(@as(u32, 1), digits(9));
    try testing.expectEqual(@as(u32, 2), digits(10));
    try testing.expectEqual(@as(u32, 10), digits(id_max));
}

const too_long_cursor: [cursor_size_max + 1]u8 = @splat('x');
