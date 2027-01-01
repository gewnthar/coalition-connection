//! Last time in game and the last login here (roadmap core 69): migration 19, and the
//! statement by which the sweep claims the characters that are due.
//!
//! Job:
//!   Migration 19 lets esi_reads hold this route's rows, and gives users `last_login_at`,
//!   which the login's own statement sets (src/users/root.zig's `NameMain`) and which stays
//!   null until someone's next login, and `last_checkin_at`, the last check-in email
//!   leadership sent them (src/admin/checkin.zig). It makes
//!   `character_online`: one time a character (`seen_at`, null when ESI knows none) and
//!   when it is next due (`due_at`, through an index). A row is there for each character
//!   that has a token and whose person ticked Last time in game: triggers add it when the
//!   tick or a token comes, and delete it with its esi_reads row whenever the character,
//!   its token or the tick goes, as character_state's go. A new grant clears a refused mark
//!   and makes the row due at once.
//!
//!   `Claim` takes up to $1 due rows, longest due first, through the index, and moves each
//!   an hour on in the same statement, so a second sweep at the same moment skips them and a
//!   read that fails waits an hour. A read that stores sets the next due time: half an hour
//!   on while the character is online (src/esi/time_in_game.zig).
//!
//! Inputs:
//!   Claimed rows read back (untrusted, decoded with named errors).
//!
//! Outputs:
//!   Statement texts; claimed (character, person) pairs.
//!
//! Limits (src/constants.zig): online_sweep_jobs_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const route = @import("route.zig");
const parts = @import("character_parts.zig");

/// The feature whose tick lets last time in game be read.
pub const feature_id: u8 = parts.Part.online.feature();
/// Its route's number in esi_reads.
pub const route_number: u8 = @backingInt(parts.Part.online.routeOf());
/// Rows one claim takes at most: one a sweep job.
pub const claim_max: u8 = constants.online_sweep_jobs_max;
/// Seconds a claimed row moves on: an hour, the offline interval of time in game
/// (src/esi/time_in_game.zig). A read that stores sets the next due time itself.
pub const due_s: u32 = 3600;

comptime {
    assert(feature_id == 2 and route_number == 8);
    assert(claim_max > 0);
    assert(due_s > constants.character_online_gap_s);
}

/// Migration 19.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE esi_reads DROP CONSTRAINT esi_reads_route_check,
    \\    ADD CONSTRAINT esi_reads_route_check CHECK (route BETWEEN 0 AND {[stored]d} OR route = {[route]d});
    \\ALTER TABLE users ADD COLUMN last_login_at timestamptz, ADD COLUMN last_checkin_at timestamptz;
    \\CREATE TABLE character_online (
    \\    character_id int8 PRIMARY KEY REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    seen_at timestamptz,
    \\    due_at timestamptz NOT NULL
    \\);
    \\CREATE INDEX character_online_due ON character_online (due_at, character_id);
    \\CREATE FUNCTION character_online_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM character_online WHERE character_id = ANY (ids);
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = ANY (ids);
    \\$forget$;
    \\CREATE FUNCTION character_online_gone() RETURNS trigger LANGUAGE plpgsql AS $gone$
    \\BEGIN
    \\    PERFORM character_online_forget(ARRAY[OLD.character_id]);
    \\    RETURN NULL;
    \\END
    \\$gone$;
    \\CREATE TRIGGER character_online_token_gone AFTER DELETE ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION character_online_gone();
    \\CREATE TRIGGER character_online_character_gone AFTER DELETE ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION character_online_gone();
    \\CREATE FUNCTION character_online_unticked() RETURNS trigger LANGUAGE plpgsql AS $unticked$
    \\BEGIN
    \\    IF OLD.feature = {[feature]d} THEN
    \\        PERFORM character_online_forget(ARRAY(SELECT character_id FROM characters WHERE user_id = OLD.user_id));
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$unticked$;
    \\CREATE TRIGGER character_online_tick_gone AFTER DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION character_online_unticked();
    \\CREATE FUNCTION character_online_ticked() RETURNS trigger LANGUAGE plpgsql AS $ticked$
    \\BEGIN
    \\    IF NEW.feature = {[feature]d} THEN
    \\        INSERT INTO character_online (character_id, due_at)
    \\            SELECT c.character_id, now() FROM characters c JOIN esi_tokens t ON t.character_id = c.character_id
    \\            WHERE c.user_id = NEW.user_id ON CONFLICT (character_id) DO NOTHING;
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$ticked$;
    \\CREATE TRIGGER character_online_tick_added AFTER INSERT ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION character_online_ticked();
    \\CREATE FUNCTION character_online_granted() RETURNS trigger LANGUAGE plpgsql AS $granted$
    \\BEGIN
    \\    UPDATE esi_reads SET refused_at = NULL WHERE route = {[route]d} AND subject = NEW.character_id
    \\        AND refused_at IS NOT NULL;
    \\    INSERT INTO character_online (character_id, due_at)
    \\        SELECT c.character_id, now() FROM characters c
    \\        JOIN user_features f ON f.user_id = c.user_id AND f.feature = {[feature]d}
    \\        WHERE c.character_id = NEW.character_id
    \\        ON CONFLICT (character_id) DO UPDATE SET due_at = least(character_online.due_at, now());
    \\    RETURN NULL;
    \\END
    \\$granted$;
    \\CREATE TRIGGER character_online_granted AFTER INSERT OR UPDATE OF scopes ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION character_online_granted()
, .{ .route = route_number, .feature = feature_id, .stored = @backingInt(route.Route.wallet_journal) });

/// Takes up to $1 due rows, longest due first, and moves each `due_s` on: each claimed
/// character and its person. A row another claim holds is skipped. The claimed IDs are
/// gathered into an array first, so even the generic plan, which can't see $1, finds each
/// row by its key rather than joining the whole table to them.
pub const Claim = query.Statement(std.fmt.comptimePrint(
    "UPDATE character_online o SET due_at = now() + interval '{d} seconds' FROM characters c " ++
        "WHERE c.character_id = o.character_id AND o.character_id = ANY (ARRAY(SELECT character_id FROM character_online " ++
        "WHERE due_at <= now() ORDER BY due_at, character_id LIMIT $1 FOR UPDATE SKIP LOCKED)) " ++
        "RETURNING o.character_id, c.user_id",
    .{due_s},
), &.{.int8}, &.{ .int8, .int8 });

/// One claimed row.
pub const Claimed = struct { character_id: u32, user_id: u64 };

pub const RowError = error{
    /// A claimed row's character outside 1 to 2^31 - 1, or its person not a positive int8.
    RowInvalid,
};

/// Decodes one claimed row.
pub fn decodeClaimed(character: ?[]const u8, user: ?[]const u8) RowError!Claimed {
    const character_bytes = character orelse return error.RowInvalid;
    const user_bytes = user orelse return error.RowInvalid;
    const character_id = query.decodeInt(i64, character_bytes) catch return error.RowInvalid;
    const user_id = query.decodeInt(i64, user_bytes) catch return error.RowInvalid;
    if (character_id < 1 or character_id > route.id_max or user_id < 1) return error.RowInvalid;
    const claimed: Claimed = .{ .character_id = @intCast(character_id), .user_id = @intCast(user_id) };
    assert(claimed.character_id >= 1 and claimed.user_id >= 1);
    return claimed;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

test "online: the migration adds the last login, the time and its triggers" {
    try testing.expect(contains(schema_sql, "CHECK (route BETWEEN 0 AND 6 OR route = 8);"));
    try testing.expect(contains(schema_sql, "ALTER TABLE users ADD COLUMN last_login_at timestamptz, ADD COLUMN last_checkin_at timestamptz;"));
    try testing.expect(contains(schema_sql, "CREATE INDEX character_online_due ON character_online (due_at, character_id);"));
    try testing.expect(contains(schema_sql, "DELETE FROM esi_reads WHERE route = 8 AND subject = ANY (ids);"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, schema_sql, "IF NEW.feature = 2 THEN") + std.mem.count(u8, schema_sql, "IF OLD.feature = 2 THEN"));
    try testing.expect(contains(schema_sql, "AFTER DELETE ON esi_tokens"));
    try testing.expect(contains(schema_sql, "AFTER DELETE ON characters"));
    try testing.expect(contains(schema_sql, "AFTER DELETE ON user_features"));
    try testing.expect(contains(schema_sql, "AFTER INSERT ON user_features"));
    try testing.expect(contains(schema_sql, "AFTER INSERT OR UPDATE OF scopes ON esi_tokens"));
}

test "online: a claim reads only due rows through the index and moves them an hour on" {
    try testing.expect(contains(Claim.text, "WHERE due_at <= now() ORDER BY due_at, character_id LIMIT $1 FOR UPDATE SKIP LOCKED"));
    try testing.expect(contains(Claim.text, "SET due_at = now() + interval '3600 seconds'"));
    const one = std.mem.toBytes(std.mem.nativeToBig(i64, 7));
    const big = std.mem.toBytes(std.mem.nativeToBig(i64, @as(i64, route.id_max) + 1));
    const zero = std.mem.toBytes(std.mem.nativeToBig(i64, 0));
    const claimed = try decodeClaimed(&one, &one);
    try testing.expectEqual(@as(u32, 7), claimed.character_id);
    try testing.expectError(error.RowInvalid, decodeClaimed(&big, &one));
    try testing.expectError(error.RowInvalid, decodeClaimed(&zero, &one));
    try testing.expectError(error.RowInvalid, decodeClaimed(&one, &zero));
    try testing.expectError(error.RowInvalid, decodeClaimed(null, &one));
    try testing.expectError(error.RowInvalid, decodeClaimed(&one, null));
    try testing.expectError(error.RowInvalid, decodeClaimed("\x01", &one));
}
