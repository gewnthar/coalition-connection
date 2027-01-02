//! The kinds of alert a pilot can turn on (roadmap core 72): a compile-time table, as the
//! features are (src/users/features.zig).
//!
//! Job:
//!   Name every kind with a stable number, a name, one plain sentence on when it tells,
//!   and the feature and scope its reads need, and the character part
//!   (src/esi/character_parts.zig) a scheduled read of it asks ESI for.
//!
//! Inputs:
//!   Kind numbers from a posted form or read back from Postgres (untrusted: checked
//!   against the table, with a named error).
//!
//! Outputs:
//!   A `Set` of kinds (bit `n` is kind `n`), and each kind's words.
//!
//! Limits: kind numbers 1 to 62, so a set is a positive int8.

const std = @import("std");
const assert = std.debug.assert;
const features = @import("../users/features.zig");
const scopes = @import("../sso/scopes.zig");
const parts = @import("../esi/character_parts.zig");
const planets = @import("../esi/planets.zig");
const contracts = @import("../esi/contracts.zig");
const projects = @import("../esi/projects.zig");
const industry_jobs = @import("../esi/industry_jobs.zig");

/// A set of kinds: bit `n` is the kind numbered `n`. Bit 0 is never used.
pub const Set = u64;

pub const Kind = struct {
    /// Stable: a released number never moves or names another kind.
    id: u6,
    name: []const u8,
    /// One plain sentence on when the kind tells, shown beside its checkbox.
    tells: []const u8,
    /// The feature whose tick its reads need.
    feature: u6,
    /// The scope its reads need.
    scope: scopes.Mask,
    /// The part a scheduled read asks for.
    part: parts.Part,
};

/// Every kind, by number. Add one at the end with the next number.
pub const all = [_]Kind{
    .{
        .id = 1,
        .name = "Skill queues",
        .tells = "When a character's skill queue ends within a day, and when it has stopped.",
        .feature = parts.Part.skillqueue.feature(),
        .scope = parts.Part.skillqueue.scope(),
        .part = .skillqueue,
    },
    .{
        .id = 2,
        .name = "Planet extractors",
        .tells = "When a colony's extractor stops within 4 hours, and when one has stopped.",
        .feature = parts.Part.planets.feature(),
        .scope = parts.Part.planets.scope(),
        .part = .planets,
    },
    .{
        .id = 3,
        .name = "Contracts",
        .tells = "When a contract is made out to a character, when one it issued is accepted, finished, rejected or failed, and a day before one expires or a courier contract it took is due.",
        .feature = parts.Part.contracts.feature(),
        .scope = parts.Part.contracts.scope(),
        .part = .contracts,
    },
    .{
        .id = 4,
        .name = "Corporation contracts",
        .tells = "The same for the contracts of a character's corporation.",
        .feature = parts.Part.corp_contracts.feature(),
        .scope = parts.Part.corp_contracts.scope(),
        .part = .corp_contracts,
    },
    .{
        .id = 5,
        .name = "Corporation projects",
        .tells = "When a project of a character's corporation starts, is half done, is completed, or is closed or expires before it was done, and a day before an active one ends.",
        .feature = parts.Part.corp_projects.feature(),
        .scope = parts.Part.corp_projects.scope(),
        .part = .corp_projects,
    },
    .{
        .id = 6,
        .name = "Industry jobs",
        .tells = "When a character's industry jobs are done, one alert for those that end together, and at most one every 30 minutes.",
        .feature = parts.Part.industry_jobs.feature(),
        .scope = parts.Part.industry_jobs.scope(),
        .part = .industry_jobs,
    },
    .{
        .id = 7,
        .name = "Mercenary dens",
        .tells = "When a character's mercenary den is reinforced, disabled or gone, and when one offers a new operation.",
        .feature = parts.Part.dens.feature(),
        .scope = parts.Part.dens.scope(),
        .part = .dens,
    },
    .{
        .id = 8,
        .name = "Stockpiles",
        .tells = "When a thing in a stockpile you ticked for alerts falls below what is wanted, or below its lower level; the next only once it was full again.",
        .feature = parts.Part.inventory.feature(),
        .scope = parts.Part.inventory.scope(),
        .part = .inventory,
    },
};

/// Kind 1's number, which the judging statement knows.
pub const skill_queues: u6 = 1;
/// Kind 2's number, which its judging statement knows (src/alerts/planets_watch.zig).
pub const planet_extractors: u6 = 2;
/// Kinds 3 and 4, a character's own contracts and its corporation's
/// (src/alerts/contracts_watch.zig).
pub const contracts_own: u6 = 3;
pub const contracts_corp: u6 = 4;
/// Kind 5, a character's corporation's projects (src/alerts/projects_watch.zig).
pub const projects_corp: u6 = 5;
/// Kind 6, a character's industry jobs (src/alerts/industry_watch.zig).
pub const industry_jobs_done: u6 = 6;
/// Kind 7, a character's mercenary dens (src/alerts/dens_watch.zig).
pub const mercenary_dens: u6 = 7;
/// Kind 8, a person's stockpiles (src/alerts/stockpiles_watch.zig).
pub const stockpiles_short: u6 = 8;

/// What happened, as stored in an alert's event: a queue or extractor ending soon or
/// stopped (kinds 1 and 2), or what became of a contract (kinds 3 and 4).
pub const Event = enum(u8) {
    ending = 1,
    stopped = 2,
    /// A contract made out to the character or its corporation.
    new = 3,
    /// One it issued was accepted (a courier contract taken).
    accepted = 4,
    finished = 5,
    rejected = 6,
    failed = 7,
    /// One still open expires within a day.
    expiring = 8,
    /// A courier contract it took is due within a day.
    courier_due = 9,
    /// A project of the corporation seen for the first time, active.
    project_new = 10,
    /// An active project half done.
    project_half = 11,
    project_completed = 12,
    /// Closed, or expired, before it was done.
    project_closed = 13,
    /// An active project ends within a day.
    project_ending = 14,
    /// One or more industry jobs are done.
    jobs_done = 15,
    /// A mercenary den is reinforced: its time is when the reinforcement ends.
    den_reinforced = 16,
    den_disabled = 17,
    /// A den no longer listed by a whole read.
    den_gone = 18,
    /// A den offers an operation not told before: its time is when the operation expires.
    den_operation = 19,
    /// Things of a stockpile fell below what is wanted, or below their lower level.
    stockpile_short = 20,
};

/// Whether an alert of `kind` may say `event`, a number read back from storage.
pub fn eventFits(kind: u6, event: i64) bool {
    assert(kind >= 1 and kind <= all.len);
    assert(@backingInt(Event.stockpile_short) < 32);
    if (kind == stockpiles_short) return event == @backingInt(Event.stockpile_short);
    if (kind == mercenary_dens) return event >= @backingInt(Event.den_reinforced) and event <= @backingInt(Event.den_operation);
    if (kind == industry_jobs_done) return event == @backingInt(Event.jobs_done);
    if (isContracts(kind)) return event >= @backingInt(Event.new) and event <= @backingInt(Event.courier_due);
    if (kind == projects_corp) return event >= @backingInt(Event.project_new) and event <= @backingInt(Event.project_ending);
    return event == @backingInt(Event.ending) or event == @backingInt(Event.stopped);
}

pub fn isContracts(kind: u6) bool {
    assert(kind >= 1);
    assert(kind <= all.len);
    return kind == contracts_own or kind == contracts_corp;
}

/// Whether an alert of `kind` carries words of its own from storage (the planet, or the
/// contract), which every one of those kinds does.
pub fn hasWords(kind: u6) bool {
    assert(kind >= 1);
    assert(kind <= all.len);
    return kind == planet_extractors or isContracts(kind) or kind == projects_corp or kind == industry_jobs_done or kind == mercenary_dens or
        kind == stockpiles_short;
}

/// What a contract alert says before the contract's words, by event; an expiring or due
/// one puts its time and `contract_at_end` between.
const contract_prefixes = [_][]const u8{
    "New contract from ",
    "Contract accepted by ",
    "Contract finished by ",
    "Contract rejected by ",
    "Contract failed, taken by ",
    "Contract expires within a day, at ",
    "Courier contract due within a day, at ",
};
pub const contract_at_end = ": ";

fn contractPrefix(event: Event) []const u8 {
    assert(@backingInt(event) >= @backingInt(Event.new));
    const prefix = contract_prefixes[@backingInt(event) - @backingInt(Event.new)];
    assert(prefix[prefix.len - 1] == ' ');
    return prefix;
}

comptime {
    assert(contract_prefixes.len == @backingInt(Event.courier_due) - @backingInt(Event.new) + 1);
    assert(project_prefixes.len == @backingInt(Event.project_ending) - @backingInt(Event.project_new) + 1);
    assert(den_prefixes.len == @backingInt(Event.den_operation) - @backingInt(Event.den_reinforced) + 1);
}

/// What a project alert says before the project's words, by event; an ending one puts its
/// time and `contract_at_end` between. A closed one's words say "closed" or "expired".
const project_prefixes = [_][]const u8{
    "New corporation project: ",
    "Corporation project half done: ",
    "Corporation project completed: ",
    "Corporation project ",
    "Corporation project ends within a day, at ",
};

/// What a den alert says before the den's words, by event; a reinforced one and an
/// operation put their time and `contract_at_end` between.
const den_prefixes = [_][]const u8{
    "Mercenary den reinforced until ",
    "Mercenary den disabled: ",
    "Mercenary den gone: ",
    "New mercenary operation, expires ",
};

fn denPrefix(event: Event) []const u8 {
    assert(@backingInt(event) >= @backingInt(Event.den_reinforced));
    const prefix = den_prefixes[@backingInt(event) - @backingInt(Event.den_reinforced)];
    assert(prefix[prefix.len - 1] == ' ');
    return prefix;
}

fn projectPrefix(event: Event) []const u8 {
    assert(@backingInt(event) >= @backingInt(Event.project_new));
    const prefix = project_prefixes[@backingInt(event) - @backingInt(Event.project_new)];
    assert(prefix[prefix.len - 1] == ' ');
    return prefix;
}

/// The longest prefix of any contract or project alert.
const prefix_size_max: u32 = longest: {
    var longest: u32 = 0;
    for (contract_prefixes ++ project_prefixes ++ den_prefixes) |prefix| longest = @max(longest, prefix.len);
    break :longest longest;
};

/// What a planet extractors alert says, after the planet: an extractor stops within 4
/// hours, at a time; or one has stopped, at a time.
pub const extractor_ending = "An extractor stops within 4 hours, at ";
pub const extractor_stopped = "An extractor has stopped";
pub const extractor_on = " on ";
/// Writes what an alert of `kind` says: by `stopped` its event, its time `about` if it has
/// one, and for a planet's alert the planet's words, as they are (escape them first where
/// that is needed). Every line fits `wordsSize` of the words' length: the caller proves the room.
pub fn writeWords(writer: *std.Io.Writer, kind: u6, event: Event, about: ?[]const u8, planet: []const u8) std.Io.Writer.Error!void {
    assert(eventFits(kind, @backingInt(event)));
    assert((planet.len > 0) == hasWords(kind));
    const start = writer.end;
    const stopped = event == .stopped;
    if (kind == mercenary_dens) {
        try writer.writeAll(denPrefix(event));
        if (event == .den_reinforced or event == .den_operation) {
            try writer.print("{s}" ++ contract_at_end, .{about orelse queue_ending_unknown});
        }
        try writer.writeAll(planet);
    } else if (kind == industry_jobs_done or kind == stockpiles_short) {
        // The words from storage say it all: how many, which, and how many more.
        try writer.writeAll(planet);
    } else if (kind == projects_corp) {
        try writer.writeAll(projectPrefix(event));
        if (event == .project_ending) try writer.print("{s}" ++ contract_at_end, .{about orelse queue_ending_unknown});
        try writer.writeAll(planet);
    } else if (isContracts(kind)) {
        try writer.writeAll(contractPrefix(event));
        if (event == .expiring or event == .courier_due) {
            try writer.print("{s}" ++ contract_at_end, .{about orelse queue_ending_unknown});
        }
        try writer.writeAll(planet);
    } else if (kind == skill_queues) {
        if (stopped) {
            try writer.writeAll(queue_stopped);
            if (about) |at| try writer.print(queue_stopped_at ++ "{s}" ++ queue_stopped_at_end, .{at});
        } else try writer.print(queue_ending ++ "{s}", .{about orelse queue_ending_unknown});
    } else if (stopped) {
        try writer.print(extractor_stopped ++ extractor_on ++ "{s}", .{planet});
        if (about) |at| try writer.print(queue_stopped_at ++ "{s}" ++ queue_stopped_at_end, .{at});
    } else {
        try writer.print(extractor_ending ++ "{s}" ++ extractor_on ++ "{s}", .{ about orelse queue_ending_unknown, planet });
    }
    assert(writer.end - start <= wordsSize(@max(about_words_size_max, @as(u32, @intCast(planet.len)))));
}

/// Characters of a system's name a planet's words keep. Reason: EVE's longest are under
/// 20; a longer one is cut, so the words stay within `planet_words_size_max` and an
/// email of alerts within `mail_text_size_max`.
pub const planet_system_chars_max: u32 = 20;
/// The longest planet's words (`wordsSql` writes them): a system's name of up to
/// `planet_system_chars_max` characters of up to 4 bytes, a comma, and the type (32 bytes
/// hold ", Temperate planet").
pub const planet_words_size_max: u32 = 4 * planet_system_chars_max + 32;
/// The longest words from storage an alert of any kind carries: a planet's at their
/// longest. A contract's (a name, its title and its amount) may be longer, and are cut
/// to fit by `cutWords`, so an email of alerts stays within `mail_text_size_max`.
pub const about_words_size_max: u32 = planet_words_size_max;
/// Characters of a contract's words `wordsSql` writes at most: `cutWords` then cuts them
/// to `about_words_size_max` bytes.
pub const contract_words_chars_max: u32 = about_words_size_max;

/// The longest start of `bytes`, UTF-8 read back from storage, that fits
/// `about_words_size_max` and ends at a character's edge.
pub fn cutWords(bytes: []const u8) []const u8 {
    assert(bytes.len <= 4 * contract_words_chars_max);
    var len: usize = @min(bytes.len, about_words_size_max);
    // Back off past at most three continuation bytes to a character's start.
    var steps: u8 = 0;
    while (steps < 4 and len < bytes.len and len > 0 and (bytes[len] & 0xc0) == 0x80) : (steps += 1) len -= 1;
    assert(len <= about_words_size_max);
    assert(len == bytes.len or (bytes[len] & 0xc0) != 0x80);
    return bytes[0..len];
}

/// The longest words an alert says, with a time of up to 32 bytes and words from storage
/// of up to `planet` bytes.
pub fn wordsSize(planet: u32) u32 {
    assert(planet >= about_words_size_max);
    assert(planet <= 2 * about_words_size_max);
    return @intCast(@max(
        prefix_size_max + 32 + contract_at_end.len + planet,
        queue_ending.len + @max(32, queue_ending_unknown.len),
        queue_stopped.len + queue_stopped_at.len + 32 + queue_stopped_at_end.len,
        extractor_ending.len + @max(32, queue_ending_unknown.len) + extractor_on.len + planet,
        extractor_stopped.len + extractor_on.len + planet + queue_stopped_at.len + 32 + queue_stopped_at_end.len,
    ));
}
/// The longest words, those from storage as they are.
pub const words_size_max: u32 = wordsSize(about_words_size_max);

/// What a skill queue alert says, on the notifications page and in its emails alike: the
/// queue ends within a day, at a time; or it has stopped, ended at a time when it has one.
pub const queue_ending = "Skill queue ends within a day, at ";
pub const queue_ending_unknown = "an unknown time";
pub const queue_stopped = "Skill queue has stopped";
pub const queue_stopped_at = " (it ended ";
pub const queue_stopped_at_end = ")";

/// SQL for a planet's words, from alert `a` (columns kind, character_id, about_id): its
/// system's name (or ID) and type, from the character's shown read; "Planet <ID>" once the
/// colony is gone; NULL for an alert of another kind.
pub fn wordsSql(comptime a: []const u8) []const u8 {
    return comptime words: {
        assert(a.len > 0);
        var types: []const u8 = "CASE pc.planet_type";
        for (std.enums.values(planets.PlanetType)) |planet| {
            types = types ++ std.fmt.comptimePrint(" WHEN {d} THEN '{s}'", .{ @backingInt(planet), planet.label() });
        }
        const result = std.fmt.comptimePrint("CASE WHEN {[a]s}.kind = {[kind]d} THEN coalesce((SELECT coalesce(left(sy.name, {[chars]d}), 'System ' || pc.system_id) || ', ' || " ++
            "{[types]s} END || ' planet' FROM character_planets cp JOIN planet_colonies pc ON pc.character_id = cp.character_id " ++
            "AND pc.read = cp.shown AND pc.planet_id = {[a]s}.about_id LEFT JOIN sde_systems sy ON sy.id = pc.system_id " ++
            "WHERE cp.character_id = {[a]s}.character_id), 'Planet ' || {[a]s}.about_id) " ++ contractWordsSql(a) ++ " " ++ projectWordsSql(a) ++ " " ++ jobsWordsSql(a) ++ " " ++ densWordsSql(a) ++ " " ++ stockpileWordsSql(a) ++ " END", .{ .a = a, .kind = planet_extractors, .types = types, .chars = planet_system_chars_max });
        assert(result.len > a.len);
        break :words result;
    };
}

/// The WHEN of `wordsSql` for a contract's alert: who (for what someone did), the title or
/// else the type, cut to fit the line, and the price (a courier contract's reward), from the contract as last
/// read; "contract <ID>" once it is gone, or the character left the corporation, after
/// "someone: " where the alert names who did it. A name
/// not yet known is its ID.
fn contractWordsSql(comptime a: []const u8) []const u8 {
    return comptime words: {
        assert(a.len > 0);
        var types: []const u8 = "CASE ct.type";
        for (std.enums.values(contracts.Type)) |t| {
            const label = switch (t) {
                .unknown => "Contract",
                .item_exchange => "Item exchange",
                .auction => "Auction",
                .courier => "Courier",
                .loan => "Loan",
            };
            types = types ++ std.fmt.comptimePrint(" WHEN {d} THEN '{s}'", .{ @backingInt(t), label });
        }
        const result = std.fmt.comptimePrint("WHEN {[a]s}.kind IN ({[own]d}, {[corp]d}) THEN left(coalesce((SELECT p.who || " ++
            "CASE WHEN octet_length(left(p.title, q.room)) <= q.room THEN left(p.title, q.room) ELSE left(p.title, q.room / 4) END || p.amount " ++
            "FROM contracts ct LEFT JOIN eve_names n ON n.id = CASE WHEN {[a]s}.event = {[new]d} THEN ct.issuer_id ELSE ct.acceptor_id END, " ++
            "LATERAL (SELECT CASE WHEN {[a]s}.event BETWEEN {[new]d} AND {[failed]d} THEN coalesce(left(n.name, {[name]d}), '#' || " ++
            "CASE WHEN {[a]s}.event = {[new]d} THEN ct.issuer_id ELSE ct.acceptor_id END) || ': ' ELSE '' END AS who, " ++
            "CASE WHEN ct.title = '' THEN {[types]s} END ELSE ct.title END AS title, ', ' || to_char(CASE WHEN ct.type = {[courier]d} " ++
            "THEN ct.reward_cents ELSE ct.price_cents END / 100, 'FM999,999,999,999,999,990') || ' ISK' AS amount) p, " ++
            "LATERAL (SELECT greatest(0, {[bytes]d} - octet_length(p.who) - octet_length(p.amount)) AS room) q " ++
            "WHERE ct.corporation = ({[a]s}.kind = {[corp]d}) " ++
            "AND ct.owner_id = CASE WHEN {[a]s}.kind = {[own]d} THEN {[a]s}.character_id ELSE (SELECT oc.corporation_id FROM characters oc " ++
            "WHERE oc.character_id = {[a]s}.character_id) END AND ct.contract_id = {[a]s}.about_id), CASE WHEN {[a]s}.event BETWEEN {[new]d} AND {[failed]d} THEN 'someone: ' ELSE '' END || " ++
            "'contract ' || {[a]s}.about_id), {[chars]d})", .{
            .chars = contract_words_chars_max,
            // The title is cut to what the line leaves after who and how much, so the
            // amount always shows; a name keeps at most EVE's 37 characters.
            .bytes = about_words_size_max,
            .name = 37,
            .a = a,
            .own = contracts_own,
            .corp = contracts_corp,
            .new = @backingInt(Event.new),
            .failed = @backingInt(Event.failed),
            .types = types,
            .courier = @backingInt(contracts.Type.courier),
        });
        assert(result.len > a.len);
        break :words result;
    };
}

/// The WHEN of `wordsSql` for a project's alert, from the project as last read: its name
/// and, by event, what is to do and what it pays, how far it is, or "closed" or "expired"
/// and how far it got. The name is cut to what the line leaves, so the numbers always
/// show; "a project no longer kept" once it is gone, or the character left its
/// corporation.
fn projectWordsSql(comptime a: []const u8) []const u8 {
    return comptime words: {
        assert(a.len > 0);
        const number = "'FM999,999,999,999,999,990'";
        const result = std.fmt.comptimePrint("WHEN {[a]s}.kind = {[kind]d} THEN left(coalesce((SELECT q.head || " ++
            "CASE WHEN octet_length(left(p.name, q.room)) <= q.room THEN left(p.name, q.room) ELSE left(p.name, q.room / 4) END || q.tail " ++
            "FROM projects p, LATERAL (SELECT to_char(p.current, {[number]s}) || ' of ' || to_char(p.desired, {[number]s}) AS done) d, " ++
            "LATERAL (SELECT CASE WHEN {[a]s}.event = {[closed]d} THEN CASE WHEN p.state = {[expired]d} THEN 'expired' ELSE 'closed' END " ++
            "|| ' at ' || d.done || ': ' ELSE '' END AS head, CASE {[a]s}.event WHEN {[new]d} THEN ', ' || to_char(p.desired, {[number]s}) || ' to do' || " ++
            "CASE WHEN p.reward_cents > 0 THEN ', ' || to_char(p.reward_cents / 100, {[number]s}) || ' ISK' ELSE '' END " ++
            "WHEN {[half]d} THEN ', ' || d.done WHEN {[ending]d} THEN ', ' || d.done ELSE '' END AS tail) t, " ++
            "LATERAL (SELECT t.head, t.tail, greatest(0, {[bytes]d} - octet_length(t.head) - octet_length(t.tail)) AS room) q " ++
            "WHERE p.number = {[a]s}.about_id AND p.corporation_id = (SELECT oc.corporation_id FROM characters oc " ++
            "WHERE oc.character_id = {[a]s}.character_id)), 'a project no longer kept'), {[chars]d})", .{
            .a = a,
            .kind = projects_corp,
            .number = number,
            .closed = @backingInt(Event.project_closed),
            .expired = @backingInt(projects.State.expired),
            .new = @backingInt(Event.project_new),
            .half = @backingInt(Event.project_half),
            .ending = @backingInt(Event.project_ending),
            .bytes = about_words_size_max,
            .chars = contract_words_chars_max,
        });
        assert(result.len > a.len);
        break :words result;
    };
}

/// The WHEN of `wordsSql` for an industry jobs alert, from what the alert kept
/// (`industry_alert_words`, as the jobs go once delivered): how many are done, the first
/// one's product (or blueprint, with none) by its name in the static data, its activity
/// but for manufacturing and one EVE hasn't named, its runs, and how many more. The name is
/// cut to what the line leaves, so the numbers always show.
/// The WHEN of `wordsSql` for a stockpile's alert, from the words kept with it: the
/// stockpile's name, how many things, the first one's type and its held and wanted
/// amounts. The name and the type are cut to what the line leaves, so the numbers show.
fn stockpileWordsSql(comptime a: []const u8) []const u8 {
    return comptime words: {
        assert(a.len > 0);
        const number = "'FM999,999,999,999,990'";
        const result = std.fmt.comptimePrint("WHEN {[a]s}.kind = {[kind]d} THEN left(coalesce((SELECT 'Stockpile ' || " ++
            "CASE WHEN octet_length(left(w.name, {[name]d})) <= {[name]d} THEN left(w.name, {[name]d}) ELSE left(w.name, {[name]d} / 4) END || ': ' || " ++
            "CASE WHEN octet_length(left(n.name, q.room)) <= q.room THEN left(n.name, q.room) ELSE left(n.name, q.room / 4) END || q.tail " ++
            "FROM stockpile_alert_words w LEFT JOIN sde_types st ON st.id = w.type_id, LATERAL (SELECT coalesce(st.name, 'Type ' || w.type_id) AS name) n, " ++
            "LATERAL (SELECT ', ' || to_char(w.held, {[number]s}) || ' of ' || to_char(w.wanted, {[number]s}) || " ++
            "CASE WHEN w.things > 1 THEN ', and ' || (w.things - 1) || ' more short' ELSE ' short' END AS tail) h, " ++
            "LATERAL (SELECT h.tail, greatest(0, {[bytes]d} - {[head]d} - octet_length(h.tail)) AS room) q " ++
            "WHERE w.alert_id = {[a]s}.id), 'A stockpile is short'), {[chars]d})", .{
            .a = a,
            .kind = stockpiles_short,
            .number = number,
            // "Stockpile " and ": " around a name of at most `name` bytes.
            .name = stockpile_name_bytes_max,
            .head = stockpile_name_bytes_max + 12,
            .bytes = about_words_size_max,
            .chars = contract_words_chars_max,
        });
        assert(result.len > a.len);
        break :words result;
    };
}

/// Bytes of a stockpile's name its alert keeps, so the thing and the numbers fit too.
pub const stockpile_name_bytes_max: u32 = 32;

fn jobsWordsSql(comptime a: []const u8) []const u8 {
    return comptime words: {
        assert(a.len > 0);
        var activities: []const u8 = "CASE w.activity";
        for (0..12) |number| {
            const label = industry_jobs.activityLabel(@intCast(number));
            if (number == 1 or std.mem.eql(u8, label, "job")) continue;
            activities = activities ++ std.fmt.comptimePrint(" WHEN {d} THEN ', {s}'", .{ number, label });
        }
        activities = activities ++ " ELSE '' END";
        const number = "'FM999,999,999,990'";
        const result = std.fmt.comptimePrint("WHEN {[a]s}.kind = {[kind]d} THEN left(coalesce((SELECT q.head || " ++
            "CASE WHEN octet_length(left(n.name, q.room)) <= q.room THEN left(n.name, q.room) ELSE left(n.name, q.room / 4) END || q.tail " ++
            "FROM industry_alert_words w LEFT JOIN sde_types st ON st.id = w.type_id, LATERAL (SELECT coalesce(st.name, 'Type ' || w.type_id) AS name) n, " ++
            "LATERAL (SELECT w.jobs || CASE WHEN w.jobs = 1 THEN ' industry job is done: ' ELSE ' industry jobs are done: ' END AS head, " ++
            "{[activities]s} || ', ' || to_char(w.runs, {[number]s}) || CASE WHEN w.runs = 1 THEN ' run' ELSE ' runs' END || " ++
            "CASE WHEN w.jobs > 1 THEN ', and ' || (w.jobs - 1) || ' more' ELSE '' END AS tail) h, " ++
            "LATERAL (SELECT h.head, h.tail, greatest(0, {[bytes]d} - octet_length(h.head) - octet_length(h.tail)) AS room) q " ++
            "WHERE w.alert_id = {[a]s}.id), 'Industry jobs are done'), {[chars]d})", .{
            .a = a,
            .kind = industry_jobs_done,
            .activities = activities,
            .number = number,
            .bytes = about_words_size_max,
            .chars = contract_words_chars_max,
        });
        assert(result.len > a.len);
        break :words result;
    };
}

/// The WHEN of `wordsSql` for a den alert: the planet the alert kept.
fn densWordsSql(comptime a: []const u8) []const u8 {
    return comptime words: {
        assert(a.len > 0);
        const result = std.fmt.comptimePrint("WHEN {[a]s}.kind = {[kind]d} THEN coalesce('the den on planet ' || {[a]s}.about_id, 'a den')", .{ .a = a, .kind = mercenary_dens });
        assert(result.len > a.len);
        break :words result;
    };
}

/// Every kind's bit.
pub const known: Set = set: {
    var bits: Set = 0;
    for (all) |kind| bits |= @as(Set, 1) << kind.id;
    break :set bits;
};

comptime {
    @setEvalBranchQuota(10_000);
    assert(all.len > 0 and all.len <= 62);
    assert(all[skill_queues - 1].part == .skillqueue);
    assert(all[planet_extractors - 1].part == .planets);
    for (all, 0..) |kind, index| {
        // Numbered from 1 with no gaps, never 63: every set is a positive int8.
        assert(kind.id == index + 1 and kind.id <= 62);
        assert(kind.name.len > 0 and kind.tells.len > 0);
        // The scope is the part's and its feature's: one, both of Mercenary dens', or the
        // Inventory's three.
        assert(@popCount(kind.scope) == @as(u8, switch (kind.part) {
            .dens => 2,
            .inventory => 3,
            else => 1,
        }) and kind.scope == kind.part.scope());
        const feature = features.byId(kind.feature) catch unreachable;
        assert((feature.scopes & kind.scope) != 0 and kind.feature == kind.part.feature());
        // Names and sentences go into a page's markup as they are.
        for (kind.name ++ kind.tells) |byte| assert(byte >= 0x20 and byte < 0x7f and byte != '<' and byte != '&' and byte != '"' and byte != '>');
    }
    assert((known & 1) == 0 and known < (@as(Set, 1) << 63));
}

pub const Error = error{
    /// A kind number outside the table, or a set read back with a bit outside it.
    KindUnknown,
};

/// The kind numbered `id`, or `KindUnknown`.
pub fn byId(id: u64) Error!*const Kind {
    assert(known != 0);
    if (id == 0 or id > all.len) return error.KindUnknown;
    const kind = &all[@intCast(id - 1)];
    assert(kind.id == id);
    return kind;
}

/// A set read back from storage: refused if it names a kind the table doesn't.
pub fn setOf(bits: i64) Error!Set {
    if (bits < 0) return error.KindUnknown;
    const set: Set = @intCast(bits);
    if ((set & ~known) != 0) return error.KindUnknown;
    return set;
}

/// SQL for the name of the kind numbered by column `column`: an audit entry's detail.
pub fn nameCase(comptime column: []const u8) []const u8 {
    return comptime text: {
        assert(column.len > 0 and all.len > 0);
        var text: []const u8 = "CASE " ++ column;
        for (all) |kind| text = text ++ std.fmt.comptimePrint(" WHEN {d} THEN '{s}'", .{ kind.id, kind.name });
        // Never NULL, which the detail column refuses: a number the table lacks is named as one.
        const result = text ++ " ELSE 'kind ' || " ++ column ++ " END";
        assert(std.mem.startsWith(u8, result, "CASE ") and result.len > column.len);
        break :text result;
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "kinds: the table maps numbers to features and parts, and unknown numbers are refused" {
    const queues = try byId(1);
    try testing.expectEqualStrings("Skill queues", queues.name);
    try testing.expectEqual(@as(u6, 1), queues.feature);
    try testing.expectEqual(parts.Part.skillqueue, queues.part);
    try testing.expectError(error.KindUnknown, byId(0));
    try testing.expectError(error.KindUnknown, byId(all.len + 1));
    try testing.expectEqual(@as(Set, 2), try setOf(2));
    try testing.expectEqual(@as(Set, 0), try setOf(0));
    try testing.expectError(error.KindUnknown, setOf(-1));
    try testing.expectError(error.KindUnknown, setOf(1));
    try testing.expectEqual(@as(Set, 6), try setOf(6));
    try testing.expectEqual(@as(Set, 30), try setOf(30));
    try testing.expectEqual(@as(Set, 126), try setOf(126));
    try testing.expectEqual(@as(Set, 254), try setOf(254));
    try testing.expectEqual(@as(Set, 510), try setOf(510));
    try testing.expectError(error.KindUnknown, setOf(512));
    try testing.expectEqualStrings("CASE kind WHEN 1 THEN 'Skill queues' WHEN 2 THEN 'Planet extractors' WHEN 3 THEN 'Contracts' WHEN 4 THEN 'Corporation contracts' WHEN 5 THEN 'Corporation projects' WHEN 6 THEN 'Industry jobs' WHEN 7 THEN 'Mercenary dens' WHEN 8 THEN 'Stockpiles' ELSE 'kind ' || kind END", nameCase("kind"));
    const extractors = try byId(2);
    try testing.expectEqual(parts.Part.planets, extractors.part);
    try testing.expectEqual(@as(u6, 4), extractors.feature);
}

test "kinds: a project alert says its event, an ending one its time, and only events 10 to 14 fit" {
    var buffer: [words_size_max]u8 = undefined;
    const cases = [_]struct { event: Event, about: ?[]const u8, expected: []const u8 }{
        .{ .event = .project_new, .about = null, .expected = "New corporation project: Mine, 50,000 to do, 12,500,000 ISK" },
        .{ .event = .project_half, .about = null, .expected = "Corporation project half done: Mine, 26,000 of 50,000" },
        .{ .event = .project_completed, .about = null, .expected = "Corporation project completed: Mine" },
        .{ .event = .project_closed, .about = null, .expected = "Corporation project closed at 31,000 of 50,000: Mine" },
        .{ .event = .project_ending, .about = "2026-12-30 10:00", .expected = "Corporation project ends within a day, at 2026-12-30 10:00: Mine, 31,000 of 50,000" },
    };
    const words = [_][]const u8{ "Mine, 50,000 to do, 12,500,000 ISK", "Mine, 26,000 of 50,000", "Mine", "closed at 31,000 of 50,000: Mine", "Mine, 31,000 of 50,000" };
    for (cases, words) |case, said| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try writeWords(&writer, projects_corp, case.event, case.about, said);
        try testing.expectEqualStrings(case.expected, writer.buffered());
    }
    try testing.expect(eventFits(projects_corp, 10) and eventFits(projects_corp, 14));
    try testing.expect(!eventFits(projects_corp, 9) and !eventFits(projects_corp, 15) and !eventFits(projects_corp, 1));
    try testing.expect(!eventFits(contracts_corp, 10) and hasWords(projects_corp) and !isContracts(projects_corp));
}

test "kinds: an industry jobs alert says its words from storage, and only event 15 fits" {
    var buffer: [words_size_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeWords(&writer, industry_jobs_done, .jobs_done, "2026-12-30 10:00", "3 industry jobs are done: Rifter, 10 runs, and 2 more");
    try testing.expectEqualStrings("3 industry jobs are done: Rifter, 10 runs, and 2 more", writer.buffered());
    try testing.expect(eventFits(industry_jobs_done, 15) and !eventFits(industry_jobs_done, 14) and !eventFits(industry_jobs_done, 1));
    try testing.expect(!eventFits(projects_corp, 15) and hasWords(industry_jobs_done) and !isContracts(industry_jobs_done));
    const words = wordsSql("a");
    try testing.expect(std.mem.find(u8, words, "WHEN a.kind = 6 THEN") != null);
    try testing.expect(std.mem.find(u8, words, "WHERE w.alert_id = a.id") != null);
    // Manufacturing and an activity EVE hasn't named say none; the others say theirs.
    try testing.expect(std.mem.find(u8, words, "CASE w.activity WHEN 3 THEN ', time research' WHEN 4 THEN ', material research' WHEN 5 THEN ', copying' " ++
        "WHEN 8 THEN ', invention' WHEN 9 THEN ', reaction' WHEN 11 THEN ', reaction' ELSE '' END") != null);
}

test "kinds: a stockpile alert says its words from storage, and only event 20 fits" {
    var buffer: [words_size_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeWords(&writer, stockpiles_short, .stockpile_short, null, "Stockpile Doctrine: Tritanium, 10 of 1,000, and 2 more short");
    try testing.expectEqualStrings("Stockpile Doctrine: Tritanium, 10 of 1,000, and 2 more short", writer.buffered());
    try testing.expect(eventFits(stockpiles_short, 20) and !eventFits(stockpiles_short, 19) and !eventFits(mercenary_dens, 20));
    try testing.expect(hasWords(stockpiles_short) and !isContracts(stockpiles_short));
    try testing.expectEqual(parts.Part.inventory, all[stockpiles_short - 1].part);
    const words = wordsSql("a");
    try testing.expect(std.mem.find(u8, words, "WHEN a.kind = 8 THEN") != null);
    try testing.expect(std.mem.find(u8, words, "FROM stockpile_alert_words w") != null);
    try testing.expect(std.mem.find(u8, words, "greatest(0, 112 - 44 - octet_length(h.tail))") != null);
}

test "kinds: a den alert says its event, a reinforcement's or operation's time, and only events 16 to 19 fit" {
    var buffer: [words_size_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeWords(&writer, mercenary_dens, .den_reinforced, "2026-12-31 18:00", "the den on planet 40009081");
    try testing.expectEqualStrings("Mercenary den reinforced until 2026-12-31 18:00: the den on planet 40009081", writer.buffered());
    writer = .fixed(&buffer);
    try writeWords(&writer, mercenary_dens, .den_gone, null, "the den on planet 40009081");
    try testing.expectEqualStrings("Mercenary den gone: the den on planet 40009081", writer.buffered());
    writer = .fixed(&buffer);
    try writeWords(&writer, mercenary_dens, .den_operation, null, "a den");
    try testing.expectEqualStrings("New mercenary operation, expires an unknown time: a den", writer.buffered());
    try testing.expect(eventFits(mercenary_dens, 16) and eventFits(mercenary_dens, 19));
    try testing.expect(!eventFits(mercenary_dens, 15) and !eventFits(mercenary_dens, 20) and !eventFits(industry_jobs_done, 16));
    try testing.expect(hasWords(mercenary_dens) and !isContracts(mercenary_dens));
    try testing.expect(std.mem.find(u8, wordsSql("a"), "WHEN a.kind = 7 THEN coalesce('the den on planet ' || a.about_id, 'a den')") != null);
}
