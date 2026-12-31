//! What corporation project reads keep in Postgres (roadmap core 74, second part):
//! migration 31's lists of projects, and the statements that store a read page by page.
//!
//! Job:
//!   A corporation's list is read with one member's token, as its contracts are. A read
//!   takes a new read number for its list (`Begin`, which also names the corporation now
//!   and gives the cursor kept from the last read: "0" for a list never read). Each page's
//!   projects and the cursor to read after next are stored in one statement
//!   (`StorePage`), so a read that stops between two pages loses nothing and the next one
//!   goes on from where it stood. A cursor ESI refuses is set back to "0" (`Restart`).
//!
//!   Only a project's details say when it ends: `DueDetails` names the active projects
//!   whose details were never read, or whose end comes within a day and a round and was
//!   read before that, at most `details_max`; `StoreDetail` keeps what one detail said.
//!   `Switch` is the last statement: it marks the read whole and writes the esi_reads row
//!   that vouches for it; `Stop` notes why a read was given up.
//!
//!   A list is quiet from its first read, or from a restart, until a read of it is whole:
//!   the alerts only note what such a read saw (src/alerts/projects_watch.zig).
//!
//!   Every store locks the character's token and its person's tick of Corporation
//!   projects first, and writes only while the token holds the scope, the list is still
//!   the character's corporation's, and the read number is still the list's latest. One
//!   that writes nothing tells the job the character, its token or its tick went.
//!
//!   A project is kept until `projects_kept_days` after it ended; the alerts' sweep
//!   deletes older ones. Triggers delete a corporation's list, with its projects, once
//!   nobody is left who may see it: a character of the corporation now, with a token that
//!   holds the scope and its person's tick; and a character's esi_reads row with it.
//!
//! Inputs:
//!   Parsed projects; read numbers, owners and cursors read back (untrusted, decoded with
//!   named errors).
//!
//! Outputs:
//!   Statement texts and their parameters, written into a `Texts`.
//!
//! Limits (src/constants.zig):
//!   projects_page_rows_max, projects_name_size_max, projects_details_max,
//!   projects_kept_days, postgres_send_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const scopes = @import("../sso/scopes.zig");
const features = @import("../users/features.zig");
const route = @import("route.zig");
const projects = @import("projects.zig");
const inventory_store = @import("inventory_store.zig");
const contracts_store = @import("contracts_store.zig");

pub const rows_max = projects.page_rows_max;
pub const details_max = constants.projects_details_max;
pub const kept_days = constants.projects_kept_days;

/// The feature whose tick lets projects be read.
pub const feature_id: u8 = 6;
/// The route whose esi_reads row vouches for a whole read, the character the subject.
pub const route_number: u8 = @backingInt(route.Route.corporation_projects);
pub const scope: scopes.Mask = scopes.bitOf("esi-corporations.read_projects.v1").?;
/// The state stored for an active project.
pub const active: u8 = @backingInt(projects.State.active);
/// How long before its end a project is told about, and how soon before that its
/// details are read again: a day, and one round of the sweep.
pub const ending_s: u32 = 86_400;
pub const round_s: u32 = constants.contracts_read_gap_s;

/// Why a read was given up, kept for the notifications page to tell: as contracts'.
pub const Failure = contracts_store.Failure;

comptime {
    assert((features.byId(feature_id) catch unreachable).scopes == scope);
    // The routes esi_reads took before, and this one.
    assert(route_number == 19 and contracts_store.corporation_route == 18);
    assert(details_max >= 1 and details_max <= 100);
}

/// Migration 31's lists of projects, with the triggers that forget them.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE esi_reads DROP CONSTRAINT esi_reads_route_check,
    \\    ADD CONSTRAINT esi_reads_route_check CHECK (route BETWEEN 0 AND 6 OR route IN (8, 9, 15, 17, 18, {[route]d}));
    \\CREATE TABLE project_lists (
    \\    corporation_id int8 PRIMARY KEY CHECK (corporation_id BETWEEN 1 AND {[id]d}),
    \\    latest int8 NOT NULL CHECK (latest >= 1),
    \\    after text NOT NULL DEFAULT '0' CHECK (octet_length(after) BETWEEN 1 AND {[cursor]d}),
    \\    quiet bool NOT NULL DEFAULT true,
    \\    shown int8 NOT NULL DEFAULT 0 CHECK (shown >= 0 AND shown <= latest),
    \\    shown_at timestamptz,
    \\    shown_quiet bool NOT NULL DEFAULT true,
    \\    failure int2 CHECK (failure BETWEEN 1 AND 2),
    \\    CHECK ((shown = 0) = (shown_at IS NULL))
    \\);
    \\CREATE TABLE projects (
    \\    number int8 GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    \\    corporation_id int8 NOT NULL REFERENCES project_lists ON DELETE CASCADE,
    \\    project_id uuid NOT NULL,
    \\    name text NOT NULL CHECK (octet_length(name) <= {[name]d}),
    \\    state int2 NOT NULL CHECK (state BETWEEN 0 AND {[states]d}),
    \\    current int8 NOT NULL CHECK (current BETWEEN 0 AND {[progress]d}),
    \\    desired int8 NOT NULL CHECK (desired BETWEEN 0 AND {[progress]d}),
    \\    reward_cents int8 NOT NULL CHECK (reward_cents BETWEEN 0 AND {[cents]d}),
    \\    remaining_cents int8 NOT NULL CHECK (remaining_cents BETWEEN 0 AND {[cents]d}),
    \\    changed_at timestamptz NOT NULL,
    \\    ends_at timestamptz,
    \\    detail_at timestamptz,
    \\    ended_at timestamptz,
    \\    seen_at timestamptz NOT NULL DEFAULT now(),
    \\    CHECK ((state = {[active]d}) = (ended_at IS NULL)),
    \\    UNIQUE (corporation_id, project_id)
    \\);
    \\CREATE INDEX projects_by_end ON projects (ended_at) WHERE ended_at IS NOT NULL;
    \\CREATE INDEX projects_due_details ON projects (corporation_id, detail_at) WHERE state = {[active]d};
    \\CREATE FUNCTION project_lists_tidy(corps int8[]) RETURNS void LANGUAGE sql AS $tidy$
    \\    DELETE FROM project_lists l WHERE l.corporation_id = ANY (corps) AND NOT EXISTS (
    \\        SELECT 1 FROM characters c JOIN esi_tokens t ON t.character_id = c.character_id
    \\        JOIN user_features f ON f.user_id = c.user_id AND f.feature = {[feature]d}
    \\        WHERE c.corporation_id = l.corporation_id AND t.scopes & {[scope]d} = {[scope]d});
    \\$tidy$;
    \\CREATE FUNCTION project_lists_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = ANY (ids);
    \\    SELECT project_lists_tidy(ARRAY(SELECT DISTINCT corporation_id FROM characters WHERE character_id = ANY (ids)
    \\        AND corporation_id IS NOT NULL));
    \\$forget$;
    \\CREATE FUNCTION project_lists_gone() RETURNS trigger LANGUAGE plpgsql AS $gone$
    \\BEGIN
    \\    PERFORM project_lists_forget(ARRAY[OLD.character_id]);
    \\    RETURN NULL;
    \\END
    \\$gone$;
    \\CREATE TRIGGER project_lists_token_gone AFTER DELETE ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION project_lists_gone();
    \\CREATE FUNCTION project_lists_character_gone() RETURNS trigger LANGUAGE plpgsql AS $character$
    \\BEGIN
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = OLD.character_id;
    \\    IF OLD.corporation_id IS NOT NULL THEN
    \\        PERFORM project_lists_tidy(ARRAY[OLD.corporation_id]);
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$character$;
    \\CREATE TRIGGER project_lists_character_gone AFTER DELETE ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION project_lists_character_gone();
    \\CREATE FUNCTION project_lists_corporation_left() RETURNS trigger LANGUAGE plpgsql AS $left$
    \\BEGIN
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = OLD.character_id;
    \\    PERFORM project_lists_tidy(ARRAY[OLD.corporation_id]);
    \\    RETURN NULL;
    \\END
    \\$left$;
    \\CREATE TRIGGER project_lists_corporation_left AFTER UPDATE OF corporation_id ON characters
    \\    FOR EACH ROW WHEN (OLD.corporation_id IS DISTINCT FROM NEW.corporation_id AND OLD.corporation_id IS NOT NULL)
    \\    EXECUTE FUNCTION project_lists_corporation_left();
    \\CREATE FUNCTION project_lists_unticked() RETURNS trigger LANGUAGE plpgsql AS $unticked$
    \\BEGIN
    \\    IF OLD.feature = {[feature]d} THEN
    \\        PERFORM project_lists_forget(ARRAY(SELECT character_id FROM characters WHERE user_id = OLD.user_id));
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$unticked$;
    \\CREATE TRIGGER project_lists_tick_gone AFTER DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION project_lists_unticked();
    \\CREATE FUNCTION project_lists_granted() RETURNS trigger LANGUAGE plpgsql AS $granted$
    \\BEGIN
    \\    UPDATE esi_reads SET refused_at = NULL WHERE route = {[route]d} AND subject = NEW.character_id
    \\        AND refused_at IS NOT NULL;
    \\    IF NEW.scopes & {[scope]d} = 0 THEN
    \\        PERFORM project_lists_forget(ARRAY[NEW.character_id]);
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$granted$;
    \\CREATE TRIGGER project_lists_regranted AFTER UPDATE OF scopes ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION project_lists_granted()
, .{
    .route = route_number,
    .id = route.id_max,
    .cursor = projects.cursor_size_max,
    .name = projects.name_size_max,
    .states = std.enums.values(projects.State).len - 1,
    .progress = projects.progress_max,
    .cents = constants.contracts_isk_max * 100,
    .active = active,
    .feature = feature_id,
    .scope = scope,
});

/// The lock every store takes first: the character's token and its person's tick, while
/// the character is person $2's, its token holds the scope, and it has a corporation now.
pub const guard = std.fmt.comptimePrint("WITH ok AS (SELECT t.character_id, c.corporation_id AS owner_id " ++
    "FROM esi_tokens t JOIN characters c ON c.character_id = t.character_id " ++
    "JOIN user_features f ON f.user_id = c.user_id AND f.feature = {[feature]d} WHERE t.character_id = $1 AND c.user_id = $2 " ++
    "AND t.scopes & {[scope]d} <> 0 AND c.corporation_id IS NOT NULL FOR SHARE OF t, f), ", .{ .feature = feature_id, .scope = scope });

/// The guarded list while it is still corporation $3's and read $4 is still its latest.
const current = "cur AS (SELECT l.corporation_id, ok.character_id FROM project_lists l JOIN ok ON ok.owner_id = l.corporation_id " ++
    "WHERE l.corporation_id = $3 AND l.latest = $4), ";

/// A new read number for the list of character $1's corporation, of person $2: the
/// latest plus one. Rows (read number, corporation, cursor kept).
pub const Begin = query.Statement(
    guard ++ "began AS (INSERT INTO project_lists (corporation_id, latest) SELECT owner_id, 1 FROM ok " ++
        "ON CONFLICT (corporation_id) DO UPDATE SET latest = project_lists.latest + 1 RETURNING corporation_id, latest, after) " ++
        "SELECT latest, corporation_id, after FROM began",
    &.{ .int8, .int8 },
    &.{ .int8, .int8, .text },
);

/// One page of read $4 of corporation $3's list: the cursor to read after next $5 (empty
/// to keep the one there), and lists of project IDs $6, states $7, progress $8 of $9,
/// rewards $10 and what remains of them $11 in cents, and last changes $12 (Unix
/// seconds), and names $13, each after a '~', parted by byte 31. A project seen before
/// keeps its row (and its number) with the new values.
pub const StorePage = query.Statement(
    guard ++ current ++ "kept AS (INSERT INTO projects (corporation_id, project_id, name, state, current, desired, reward_cents, " ++
        "remaining_cents, changed_at, ended_at, seen_at) SELECT cur.corporation_id, k.id, substr(k.name, 2), k.state, k.cur, k.des, k.rw, " ++
        std.fmt.comptimePrint("k.rm, to_timestamp(k.changed), CASE WHEN k.state <> {d} THEN now() END, now() ", .{active}) ++
        "FROM cur, unnest(string_to_array($6, ',')::uuid[], string_to_array($7, ',')::int2[], string_to_array($8, ',')::int8[], " ++
        "string_to_array($9, ',')::int8[], string_to_array($10, ',')::int8[], string_to_array($11, ',')::int8[], " ++
        "string_to_array($12, ',')::int8[], string_to_array($13, chr(31))) AS k(id, state, cur, des, rw, rm, changed, name) " ++
        "ON CONFLICT (corporation_id, project_id) DO UPDATE SET name = EXCLUDED.name, state = EXCLUDED.state, current = EXCLUDED.current, " ++
        "desired = EXCLUDED.desired, reward_cents = EXCLUDED.reward_cents, remaining_cents = EXCLUDED.remaining_cents, " ++
        std.fmt.comptimePrint("changed_at = EXCLUDED.changed_at, ended_at = CASE WHEN EXCLUDED.state = {d} THEN NULL ", .{active}) ++
        "ELSE coalesce(projects.ended_at, now()) END, seen_at = now()), " ++
        "moved AS (UPDATE project_lists l SET after = CASE WHEN $5 = '' THEN l.after ELSE $5 END FROM cur " ++
        "WHERE l.corporation_id = cur.corporation_id RETURNING cur.character_id) SELECT character_id FROM moved",
    &.{ .int8, .int8, .int8, .int8, .text, .text, .text, .text, .text, .text, .text, .text, .text },
    &.{.int8},
);

/// Read $4 of corporation $3's list starts again at the list's start, as a quiet read:
/// ESI refused the cursor kept.
pub const Restart = query.Statement(
    guard ++ current ++ "moved AS (UPDATE project_lists l SET after = '0', quiet = true FROM cur " ++
        "WHERE l.corporation_id = cur.corporation_id RETURNING cur.character_id) SELECT character_id FROM moved",
    &.{ .int8, .int8, .int8, .int8 },
    &.{.int8},
);

/// Which of read $4's active projects of corporation $3 want their details read: never
/// read, or ending within a day and a round and read before then. Rows (number, ID),
/// those ending soon first, so a corporation's many new projects never hold back the
/// read just before an ending is told, then one (number 0, NULL) that says the list was found.
pub const DueDetails = query.Statement(
    guard ++ current ++ std.fmt.comptimePrint("due AS (SELECT p.number, p.project_id::text AS id FROM projects p, cur " ++
        "WHERE p.corporation_id = cur.corporation_id AND p.state = {[active]d} AND (p.detail_at IS NULL OR (p.ends_at > now() " ++
        "AND p.ends_at <= now() + interval '{[soon]d} seconds' AND p.detail_at < p.ends_at - interval '{[soon]d} seconds')) " ++
        "ORDER BY p.detail_at IS NULL, p.detail_at, p.number LIMIT {[max]d}) SELECT number, id FROM due UNION ALL SELECT 0, NULL FROM cur", .{
        .active = active,
        .soon = ending_s + round_s,
        .max = details_max,
    }),
    &.{ .int8, .int8, .int8, .int8 },
    &.{ .int8, .text },
);

/// What project number $5 of read $4 of corporation $3's list said in its details: its
/// end $6 (Unix seconds, null for none), state $7, progress $8 of $9, and last change
/// $10. Its name and reward stay as the list gave them.
pub const StoreDetail = query.Statement(
    guard ++ current ++ "noted AS (UPDATE projects p SET ends_at = to_timestamp($6), detail_at = now(), state = $7, current = $8, " ++
        std.fmt.comptimePrint("desired = $9, changed_at = to_timestamp($10), ended_at = CASE WHEN $7 = {d} THEN NULL ", .{active}) ++
        "ELSE coalesce(p.ended_at, now()) END FROM cur WHERE p.number = $5 AND p.corporation_id = cur.corporation_id " ++
        "RETURNING cur.character_id) SELECT character_id FROM cur",
    &.{ .int8, .int8, .int8, .int8, .int8, .int8, .int2, .int8, .int8, .int8 },
    &.{.int8},
);

/// The esi_reads row that vouches for a read, its Expires $5 (Unix seconds), for the
/// characters `from` selects.
fn vouch(comptime from: []const u8) []const u8 {
    return std.fmt.comptimePrint("vouched AS (INSERT INTO esi_reads (route, subject, page, etag, expires_at, read_at, refused_at) " ++
        "SELECT {d}, character_id, 0, NULL, to_timestamp($5), now(), NULL FROM {s} " ++
        "ON CONFLICT (route, subject, page) DO UPDATE SET etag = NULL, expires_at = EXCLUDED.expires_at, read_at = now(), " ++
        "refused_at = NULL RETURNING subject) ", .{ route_number, from });
}

/// The last statement of a whole read $4 of corporation $3's list: whole from now, quiet
/// when it or a read before it since the list's start was, its Expires $5.
pub const Switch = query.Statement(
    guard ++ "cur AS (UPDATE project_lists l SET shown = $4, shown_at = now(), shown_quiet = l.quiet, quiet = false, failure = NULL " ++
        "FROM ok WHERE l.corporation_id = $3 AND ok.owner_id = l.corporation_id AND l.latest = $4 RETURNING ok.character_id), " ++
        vouch("cur") ++ "SELECT subject FROM vouched",
    &.{ .int8, .int8, .int8, .int8, .int8 },
    &.{.int8},
);

/// Read $4 of corporation $3's list given up for `Failure` $6, while it is still the
/// latest: noted for the notifications page, and nothing is asked again before Expires
/// $5. The cursor stays where the last stored page left it.
pub const Stop = query.Statement(
    guard ++ "cur AS (UPDATE project_lists l SET failure = $6 FROM ok WHERE l.corporation_id = $3 AND ok.owner_id = l.corporation_id " ++
        "AND l.latest = $4 RETURNING ok.character_id), " ++ vouch("cur") ++ "SELECT subject FROM vouched",
    &.{ .int8, .int8, .int8, .int8, .int8, .int2 },
    &.{.int8},
);

// ---- Parameters --------------------------------------------------------------------------

/// Bytes one project takes in the lists at their longest: its UUID, six numbers of up to
/// 20 digits, each with its separator, and its name with its marker.
const row_max: u32 = (projects.uuid_size + 1) + 6 * 21 + 2 + projects.name_size_max;

/// Bytes `Texts` holds: a page at its longest.
pub const texts_size_max: u32 = rows_max * row_max;

comptime {
    // The statement's text and parameters, with the cursor and the protocol's framing,
    // fit one send.
    assert(texts_size_max + StorePage.text.len + projects.cursor_size_max + 1024 <= constants.postgres_send_size_max);
}

/// The lists one statement sends, written one after another into one buffer.
pub const Texts = struct {
    len: u32 = 0,
    bytes: [texts_size_max]u8 = undefined,

    fn list(texts: *Texts, rows: []const P, separator: u8, comptime get: fn (*const P, *W) W.Error!void) []const u8 {
        assert(texts.len <= texts_size_max);
        assert(rows.len <= rows_max);
        // Every list of a batch at its longest: each row's parts in all of them sum to `row_max`.
        comptime assert(rows_max * row_max <= texts.bytes.len);
        const start = texts.len;
        var writer: W = .fixed(texts.bytes[texts.len..]);
        for (rows, 0..) |*row, index| {
            if (index > 0) writer.writeByte(separator) catch unreachable;
            get(row, &writer) catch unreachable;
        }
        texts.len += @intCast(writer.end);
        assert(texts.len <= texts_size_max);
        return texts.bytes[start..texts.len];
    }
};

const W = std.Io.Writer;
const P = projects.Project;

fn number(comptime field: []const u8) fn (*const P, *W) W.Error!void {
    comptime assert(@hasField(P, field));
    comptime assert(!std.mem.eql(u8, field, "name") and !std.mem.eql(u8, field, "id"));
    return struct {
        fn get(row: *const P, writer: *W) W.Error!void {
            assert(row.id[8] == '-');
            const start = writer.end;
            defer assert(writer.end > start);
            const value = @field(row, field);
            switch (@typeInfo(@TypeOf(value))) {
                .@"enum" => try writer.print("{d}", .{@backingInt(value)}),
                else => try writer.print("{d}", .{value}),
            }
        }
    }.get;
}

fn writeId(row: *const P, writer: *W) W.Error!void {
    assert(route.uuidValid(&row.id));
    try writer.writeAll(&row.id);
}

fn writeName(row: *const P, writer: *W) W.Error!void {
    assert(row.name_len <= projects.name_size_max);
    try writer.writeByte('~');
    try writer.writeAll(row.nameSlice());
}

/// `Begin`'s parameters: the character and its person.
pub fn beginParameters(character_id: u32, user_id: u64) Begin.Parameters {
    const parameters: Begin.Parameters = .{ inventory_store.characterValue(character_id), inventory_store.userValue(user_id) };
    assert(parameters.len == Begin.parameter_types.len);
    assert(parameters[0].?.int8 == character_id);
    return parameters;
}

/// The parameters every statement after `Begin` starts with.
pub const Head = struct { character_id: u32, user_id: u64, corporation_id: u32, read: i64 };

fn headValues(head: Head) [4]?query.Value {
    assert(head.corporation_id >= 1 and head.corporation_id <= route.id_max);
    assert(head.read >= 1);
    return .{
        inventory_store.characterValue(head.character_id), inventory_store.userValue(head.user_id),
        .{ .int8 = head.corporation_id },                  inventory_store.readValue(head.read),
    };
}

/// `StorePage`'s parameters for `rows` and the cursor `after` (null keeps the one
/// there), their lists written into `texts` from the start.
pub fn pageParameters(head: Head, rows: []const P, after: ?[]const u8, texts: *Texts) StorePage.Parameters {
    assert(rows.len <= rows_max);
    assert(after == null or route.cursorValid(after.?));
    texts.len = 0;
    const h = headValues(head);
    const parameters: StorePage.Parameters = .{
        h[0],                                                  h[1],                                                               h[2],                                                                 h[3],
        .{ .text = after orelse "" },                          .{ .text = texts.list(rows, ',', writeId) },                        .{ .text = texts.list(rows, ',', number("state")) },                  .{ .text = texts.list(rows, ',', number("current")) },
        .{ .text = texts.list(rows, ',', number("desired")) }, .{ .text = texts.list(rows, ',', number("reward_initial_cents")) }, .{ .text = texts.list(rows, ',', number("reward_remaining_cents")) }, .{ .text = texts.list(rows, ',', number("last_modified")) },
        .{ .text = texts.list(rows, 31, writeName) },
    };
    assert(parameters.len == StorePage.parameter_types.len);
    assert(texts.len <= texts_size_max);
    return parameters;
}

pub fn restartParameters(head: Head) Restart.Parameters {
    const parameters: Restart.Parameters = headValues(head);
    assert(parameters.len == Restart.parameter_types.len);
    assert(parameters[3].?.int8 == head.read);
    return parameters;
}

pub fn dueParameters(head: Head) DueDetails.Parameters {
    const parameters: DueDetails.Parameters = headValues(head);
    assert(parameters.len == DueDetails.parameter_types.len);
    assert(parameters[2].?.int8 == head.corporation_id);
    return parameters;
}

/// `StoreDetail`'s parameters for project number `project_number`, as its details say.
pub fn detailParameters(head: Head, project_number: u64, detail: *const P) StoreDetail.Parameters {
    assert(project_number >= 1 and project_number <= std.math.maxInt(i64));
    assert(detail.current <= projects.progress_max and detail.desired <= projects.progress_max);
    const h = headValues(head);
    const ends: ?query.Value = if (detail.expires) |at| .{ .int8 = at } else null;
    const parameters: StoreDetail.Parameters = .{
        h[0],                                   h[1],                                  h[2],                                  h[3],                              .{ .int8 = @intCast(project_number) }, ends,
        .{ .int2 = @backingInt(detail.state) }, .{ .int8 = @intCast(detail.current) }, .{ .int8 = @intCast(detail.desired) }, .{ .int8 = detail.last_modified },
    };
    assert(parameters.len == StoreDetail.parameter_types.len);
    return parameters;
}

pub fn switchParameters(head: Head, expires: i64) Switch.Parameters {
    const h = headValues(head);
    const parameters: Switch.Parameters = .{ h[0], h[1], h[2], h[3], .{ .int8 = expires } };
    assert(parameters.len == Switch.parameter_types.len);
    assert(parameters[3].?.int8 == head.read);
    return parameters;
}

pub fn stopParameters(head: Head, failure: Failure, expires: i64) Stop.Parameters {
    const h = headValues(head);
    const parameters: Stop.Parameters = .{ h[0], h[1], h[2], h[3], .{ .int8 = expires }, .{ .int2 = @backingInt(failure) } };
    assert(parameters.len == Stop.parameter_types.len);
    assert(parameters[5].?.int2 >= 1);
    return parameters;
}

/// What `Begin` gave back: the read number, the corporation, and the cursor kept.
pub const Begun = struct {
    read: u64 = 0,
    corporation_id: u32 = 0,
    after: projects.Cursor = .{},
};

/// Decodes `Begin`'s row into `out`.
pub fn decodeBegin(fields: *const [3]?[]const u8, out: *Begun) inventory_store.RowError!void {
    const read = try inventory_store.decodePositive(fields[0]);
    const corporation = try inventory_store.decodePositive(fields[1]);
    if (corporation > route.id_max) return error.RowInvalid;
    const after = fields[2] orelse return error.RowInvalid;
    if (!route.cursorValid(after)) return error.RowInvalid;
    out.read = read;
    out.corporation_id = @intCast(corporation);
    @memcpy(out.after.bytes[0..after.len], after);
    out.after.len = @intCast(after.len);
    assert(out.read >= 1 and out.corporation_id >= 1);
    assert(out.after.slice() != null);
}

/// One row of `DueDetails`: a project's number and ID, or null for the closing row that
/// says the list was found.
pub const Due = struct { number: u64, id: [projects.uuid_size]u8 };

pub fn decodeDue(number_field: ?[]const u8, id_field: ?[]const u8) inventory_store.RowError!?Due {
    const bytes = number_field orelse return error.RowInvalid;
    if (bytes.len != 8) return error.RowInvalid;
    const value = std.mem.readInt(i64, bytes[0..8], .big);
    if (value == 0) return if (id_field == null) null else error.RowInvalid;
    if (value < 0) return error.RowInvalid;
    const id = id_field orelse return error.RowInvalid;
    if (id.len != projects.uuid_size or !route.uuidValid(id[0..projects.uuid_size])) return error.RowInvalid;
    const due: Due = .{ .number = @intCast(value), .id = id[0..projects.uuid_size].* };
    assert(due.number >= 1);
    assert(due.id[8] == '-');
    return due;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "projects store: a page's lists name each field, the cursor kept or moved" {
    const static = struct {
        var rows: [rows_max]P = undefined;
        var texts: Texts = .{};
    };
    var cursor: projects.Cursor = .{};
    const body = "{\"projects\":[{\"id\":\"00000000-0000-0000-0000-000000000001\",\"name\":\"a,b\",\"state\":\"Active\"," ++
        "\"progress\":{\"current\":5,\"desired\":10},\"reward\":{\"initial\":3.5,\"remaining\":1},\"last_modified\":\"1970-01-01T00:00:10Z\"}," ++
        "{\"id\":\"00000000-0000-0000-0000-000000000002\",\"name\":\"\",\"state\":\"Closed\",\"progress\":{\"current\":0,\"desired\":1}," ++
        "\"last_modified\":\"1970-01-01T00:00:20Z\"}],\"cursor\":{\"after\":\"c2\"}}";
    const count = try projects.parsePage(body, &static.rows, &cursor);
    const head: Head = .{ .character_id = 1, .user_id = 3, .corporation_id = 2, .read = 4 };
    const p = pageParameters(head, static.rows[0..count], cursor.slice(), &static.texts);
    try testing.expectEqualStrings("c2", p[4].?.text);
    try testing.expectEqualStrings("00000000-0000-0000-0000-000000000001,00000000-0000-0000-0000-000000000002", p[5].?.text);
    try testing.expectEqualStrings("1,2", p[6].?.text);
    try testing.expectEqualStrings("5,0", p[7].?.text);
    try testing.expectEqualStrings("10,1", p[8].?.text);
    try testing.expectEqualStrings("350,0", p[9].?.text);
    try testing.expectEqualStrings("100,0", p[10].?.text);
    try testing.expectEqualStrings("10,20", p[11].?.text);
    try testing.expectEqualStrings("~a,b\x1f~", p[12].?.text);
    // An empty page keeps the cursor there.
    const empty = pageParameters(head, static.rows[0..0], null, &static.texts);
    try testing.expectEqualStrings("", empty[4].?.text);
    try testing.expectEqualStrings("", empty[5].?.text);
}

test "projects store: a page at every limit fits one send" {
    const static = struct {
        var rows: [rows_max]P = undefined;
        var texts: Texts = .{};
    };
    for (&static.rows) |*row| {
        row.* = .{ .state = .deleted, .current = projects.progress_max, .desired = projects.progress_max, .reward_initial_cents = constants.contracts_isk_max * 100, .reward_remaining_cents = constants.contracts_isk_max * 100, .last_modified = 99_999_999_999, .name_len = projects.name_size_max };
        row.id = "ffffffff-ffff-ffff-ffff-ffffffffffff".*;
        @memset(&row.name, 'x');
    }
    const cursor: [projects.cursor_size_max]u8 = @splat('c');
    const p = pageParameters(.{ .character_id = route.id_max, .user_id = std.math.maxInt(i64), .corporation_id = route.id_max, .read = std.math.maxInt(i64) }, &static.rows, &cursor, &static.texts);
    try testing.expect(static.texts.len > texts_size_max / 2);
    try testing.expectEqual(@as(usize, rows_max * (projects.name_size_max + 2) - 1), p[12].?.text.len);
}

test "projects store: statements guard by the scope and the corporation, and rows read back are checked" {
    try testing.expect(std.mem.find(u8, guard, "t.scopes & 4096 <> 0 AND c.corporation_id IS NOT NULL") != null);
    try testing.expect(std.mem.find(u8, StorePage.text, "l.latest = $4") != null);
    try testing.expect(std.mem.find(u8, Switch.text, "SELECT 19, character_id") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "route IN (8, 9, 15, 17, 18, 19)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "f.feature = 6") != null);
    try testing.expect(std.mem.find(u8, DueDetails.text, "interval '87300 seconds'") != null);
    try testing.expect(std.mem.find(u8, DueDetails.text, "LIMIT 20") != null);
    var begun: Begun = .{};
    try decodeBegin(&.{ &.{ 0, 0, 0, 0, 0, 0, 0, 2 }, &.{ 0, 0, 0, 0, 0, 0, 0, 9 }, "abc" }, &begun);
    try testing.expectEqual(@as(u64, 2), begun.read);
    try testing.expectEqual(@as(u32, 9), begun.corporation_id);
    try testing.expectEqualStrings("abc", begun.after.slice().?);
    try testing.expectError(error.RowInvalid, decodeBegin(&.{ &.{ 0, 0, 0, 0, 0, 0, 0, 2 }, &.{ 0, 0, 0, 1, 0, 0, 0, 0 }, "0" }, &begun));
    try testing.expectError(error.RowInvalid, decodeBegin(&.{ &.{ 0, 0, 0, 0, 0, 0, 0, 2 }, &.{ 0, 0, 0, 0, 0, 0, 0, 9 }, "" }, &begun));
    try testing.expectError(error.RowInvalid, decodeBegin(&.{ &.{ 0, 0, 0, 0, 0, 0, 0, 2 }, &.{ 0, 0, 0, 0, 0, 0, 0, 9 }, null }, &begun));
    const id = "00000000-0000-0000-0000-00000000000a";
    const due = (try decodeDue(&.{ 0, 0, 0, 0, 0, 0, 0, 7 }, id)).?;
    try testing.expectEqual(@as(u64, 7), due.number);
    try testing.expectEqualStrings(id, &due.id);
    try testing.expectEqual(@as(?Due, null), try decodeDue(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, null));
    try testing.expectError(error.RowInvalid, decodeDue(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, id));
    try testing.expectError(error.RowInvalid, decodeDue(&.{ 0, 0, 0, 0, 0, 0, 0, 7 }, "x"));
    try testing.expectError(error.RowInvalid, decodeDue(&.{ 0xff, 0, 0, 0, 0, 0, 0, 7 }, id));
}
