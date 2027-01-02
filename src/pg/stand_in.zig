//! A stand-in Postgres: the few backend answers the app's login and migrations need, for
//! tests, the simulator and tools/serve_check.zig.
//!
//! Job:
//!   Take a connection's frontend bytes and write what Postgres would answer: the SASL
//!   offer for the startup message, then SCRAM-SHA-256 with the given password (the
//!   client's proof checked, the server's signature sent), then queries. The answers are
//!   the ones the migrator (migrate.zig) and a plain `SELECT 1` get from a real server:
//!   the migrations table's creation, the read of its versions as one row, each step as
//!   one INSERT, which raises the schema's version; any other simple query is a syntax
//!   error. An extended query is told apart by its Parse's text: the migrator's read; the
//!   token check's reads (tokens/check.zig) and the token sweep's (tokens/sweep.zig), which
//!   find no rows, as on a database with no tokens and no check values yet; and the token
//!   check's insert, which returns the key ID its Bind named and is then forgotten, so
//!   every start finds a fresh install. With a `Users` store, it also answers the login's
//!   statements (src/users/root.zig) against that store, as Postgres would against the
//!   users and characters tables, unique key and foreign keys included, and the login's
//!   store of a sealed refresh token (src/tokens/store.zig's `Store`) into a token table
//!   that goes with its character, as `esi_tokens` does, and the admin pages' audit log
//!   entries and reads (src/admin/). With a `Groups` store too, it answers the group
//!   statements (src/storage/groups.zig) against it, as Postgres would against migration
//!   8's tables, checks, triggers and foreign keys. Any other extended query is a syntax
//!   error.
//!
//!   It does no I/O and imports nothing but std and its own files beside it, one of
//!   answers per area (stand_in_login.zig, stand_in_account.zig, stand_in_contact.zig,
//!   stand_in_checkin.zig and stand_in_groups.zig), so a build tool can take this file as a module's root alone.
//!   The schema's version is the caller's, so every connection to one stand-in database
//!   shares it.
//!
//! Inputs:
//!   The options (the user, database and password it takes, the salt, the iteration count
//!   and the server's nonce); then the bytes the client sent, any number of whole messages
//!   followed by part of one.
//!
//! Outputs:
//!   The backend messages, appended to the caller's buffer; `feed` returns how many input
//!   bytes it took, always whole messages. A wrong password, user or database is answered
//!   with Postgres's FATAL error, after which the connection takes nothing more
//!   (`closed`).
//!
//! `Process` runs it as a child process listening on a free port of 127.0.0.1, for tests
//! and tools that start the real server and need a Postgres for it to migrate: the child
//! answers every connection until the parent tells it to stop, then exits with the
//! schema's version as its status.
//!
//! Limits: `message_size_max` per frontend message, the SCRAM messages' own sizes;
//! `process_connections_max` connections to the child at once.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.standard;
const stand_in_login = @import("stand_in_login.zig");
const stand_in_shopping = @import("stand_in_shopping.zig");
const stand_in_stockpiles = @import("stand_in_stockpiles.zig");
const stand_in_account = @import("stand_in_account.zig");
const stand_in_contact = @import("stand_in_contact.zig");
const stand_in_groups = @import("stand_in_groups.zig");
const stand_in_checkin = @import("stand_in_checkin.zig");
const ContactBound = stand_in_contact.ContactBound;
pub const GroupAction = stand_in_groups.GroupAction;
pub const GroupRead = stand_in_groups.GroupRead;
pub const Groups = stand_in_groups.Groups;
pub const admin_rows_max = stand_in_groups.admin_rows_max;
pub const admin_counted_max = stand_in_groups.admin_counted_max;
const groupActionOf = stand_in_groups.groupActionOf;
const groupReadOf = stand_in_groups.groupReadOf;
pub const group_name_size_max = stand_in_groups.group_name_size_max;
pub const group_places_full_sqlstate = stand_in_groups.group_places_full_sqlstate;
pub const group_places_per_user_max = stand_in_groups.group_places_per_user_max;
pub const group_text_size_max = stand_in_groups.group_text_size_max;
pub const groups_full_sqlstate = stand_in_groups.groups_full_sqlstate;
pub const groups_max = stand_in_groups.groups_max;
pub const groups_page_rows_max = stand_in_groups.groups_page_rows_max;

/// The largest frontend message taken. Reason: a migration step with its INSERT, the
/// largest the app sends, fits well inside.
pub const message_size_max: u32 = 256 * 1024;
/// The largest SCRAM message either side writes here.
const scram_size_max: u32 = 512;
const key_size: u32 = Sha256.digest_length;
const protocol_version: i32 = 3 << 16;

pub const Options = struct {
    user: []const u8,
    database: []const u8,
    password: []const u8,
    salt: [16]u8 = "stand-in-salt-16".*,
    iterations: u32 = 4096,
    /// Appended to the client's nonce: printable, with no comma.
    server_nonce: []const u8 = "standInServerNonce",
    /// The applied version the migrator's read reports as changed since it ran, if any.
    changed: ?u32 = null,
    /// What the server's role check (src/pg/roles.zig) finds the signed-in role may do
    /// to `audit_log`: kept apart from it, as the migrate command's grants leave the
    /// app's role, or owning it or allowed to change its rows, as an owner's would be.
    audit: Audit = .kept_apart,
    /// The version the schema moves to once a role check has found it older, as when the
    /// migrate unit commits while the server waits; null leaves it where it is.
    catch_up: ?u32 = null,
    /// Refuse the migrate command's grants, as Postgres would a role without the right.
    refuse_grants: bool = false,
    /// The password salted with `salt` over `iterations` (PBKDF2), when the caller worked
    /// it out once for every connection; otherwise each login works it out again.
    salted: ?*const [key_size]u8 = null,
};

/// The password salted as SCRAM-SHA-256 stores it: PBKDF2-HMAC-SHA-256 over `salt`.
pub fn saltedPassword(options: *const Options, out: *[key_size]u8) void {
    assert(options.password.len > 0);
    assert(options.iterations >= 4096);
    std.crypto.pwhash.pbkdf2(out, options.password, &options.salt, options.iterations, HmacSha256) catch unreachable;
}

pub const Audit = enum { kept_apart, owned, writable };

/// The tags Postgres answers the migrate command's grants with, one per statement.
const grant_tags = [_][]const u8{ "DO", "REVOKE", "GRANT", "DO", "REVOKE", "GRANT", "REVOKE", "REVOKE", "REVOKE", "GRANT", "GRANT" };

pub const Error = error{
    /// The client sent something Postgres would refuse outright.
    Malformed,
    /// The caller's output buffer has no room for the answer.
    OutputFull,
};

pub const State = enum { startup, sasl_initial, sasl_response, ready, closed };

/// The output buffer the answers go into.
pub const Output = struct {
    buffer: []u8,
    length: u32 = 0,
    /// Where the open message's length word goes.
    open_at: ?u32 = null,

    pub fn begin(self: *Output, kind: u8) Error!void {
        assert(self.open_at == null);
        assert(self.length <= self.buffer.len);
        try self.bytes(&.{ kind, 0, 0, 0, 0 });
        self.open_at = self.length - 4;
    }

    pub fn bytes(self: *Output, value: []const u8) Error!void {
        assert(self.length <= self.buffer.len);
        if (self.buffer.len - self.length < value.len) return error.OutputFull;
        @memcpy(self.buffer[self.length..][0..value.len], value);
        self.length += @intCast(value.len);
    }

    pub fn int(self: *Output, comptime T: type, value: T) Error!void {
        var word: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &word, value, .big);
        try self.bytes(&word);
        assert(self.length >= @sizeOf(T));
    }

    pub fn string(self: *Output, value: []const u8) Error!void {
        assert(std.mem.findScalar(u8, value, 0) == null);
        try self.bytes(value);
        try self.bytes(&.{0});
        assert(self.length > value.len);
    }

    pub fn finish(self: *Output) void {
        const at = self.open_at.?;
        assert(self.length >= at + 4);
        std.mem.writeInt(i32, self.buffer[at..][0..4], @intCast(self.length - at), .big);
        self.open_at = null;
    }

    /// One message whose body is `body`.
    pub fn message(self: *Output, kind: u8, body: []const u8) Error!void {
        assert(self.open_at == null);
        try self.begin(kind);
        try self.bytes(body);
        self.finish();
        assert(self.open_at == null);
    }

    pub fn ready(self: *Output) Error!void {
        assert(self.open_at == null);
        try self.message('Z', "I");
    }
};

/// The extended queries the stand-in tells apart, by their Parse's text.
const Extended = enum(u8) {
    migration_read,
    keys_in_use,
    checks,
    insert_check,
    sweep_batch,
    find_character,
    create_user,
    link_alt,
    unlink,
    name_main,
    store_token,
    list_characters,
    /// The My characters pages' reads (src/users/my_characters.zig).
    my_characters,
    my_detail,
    /// A training plan's read, add and remove (src/users/training.zig).
    my_plan,
    plan_add,
    plan_remove,
    /// The inventory page's reads (src/users/inventory.zig).
    inventory_who,
    inventory_rows,
    inventory_sums,
    /// The planets page's reads (src/users/planets.zig).
    planets_who,
    planets_lines,
    /// The industry overview's reads (src/users/industry.zig).
    industry_who,
    industry_jobs,
    /// The front page's list of what needs the pilot (src/users/today.zig).
    today_needs,
    dens_who,
    dens_lines,
    fleets_page,
    fleets_ask,
    fleets_commander,
    /// The shopping lists statements (src/users/shopping.zig, stand_in_shopping.zig).
    shopping_lists,
    shopping_make,
    shopping_copy,
    shopping_rename,
    shopping_delete,
    shopping_amount,
    shopping_remove,
    shopping_add_types,
    shopping_add_named,
    shopping_head,
    shopping_things,
    /// The stockpiles statements (src/users/stockpiles.zig, stand_in_stockpiles.zig).
    stockpiles_read,
    stockpiles_make,
    stockpiles_rename,
    stockpiles_delete,
    stockpiles_place,
    stockpiles_alerts,
    stockpiles_characters,
    stockpiles_thing,
    stockpiles_remove,
    stockpiles_add_types,
    stockpiles_add_named,
    stockpiles_add_list,
    stockpiles_to_list,
    stockpiles_head,
    stockpiles_counted,
    stockpiles_things,
    stockpiles_find,
    contracts_who,
    projects_who,
    contract_rows,
    project_rows,
    /// The notifications page's read and forms (src/users/notifications.zig and
    /// src/alerts/watch.zig).
    notes_read,
    alerts_choose,
    alerts_seen,
    choose_main,
    remove_character,
    set_label,
    set_features,
    remove_access,
    read_account,
    save_account,
    /// The setup checklist's read (src/users/setup.zig).
    read_setup,
    read_leave,
    save_leave,
    append_audit,
    list_leaves,
    list_inactive,
    /// The check-in statements (src/admin/checkin.zig, stand_in_checkin.zig).
    checkin_candidates,
    checkin_queue,
    list_availability,
    /// A group statement (src/storage/groups.zig); `group_action` says which.
    group_change,
    /// A groups admin read (src/admin/group_reads.zig); `group_read` says which.
    group_read,
    /// The contact email's statements (src/users/contact.zig).
    read_contact,
    set_contact,
    read_pending,
    confirm_contact,
    remove_contact,
    /// The email choices' statements (src/users/contact_choices.zig).
    set_choices,
    turn_off_leadership,
    turn_off_alerts,
    /// The affiliation sweep's read of due characters (src/esi/affiliation.zig).
    due_affiliations,
    /// The name sweep's read of IDs with no name (src/esi/names.zig).
    due_names,
    /// The Discord sweep's pick (src/alerts/hook.zig): nobody's turn has come.
    due_hooks,
    /// The server's check of its role and the schema's version (src/pg/roles.zig).
    role_check,
    unknown,
};

const Known = struct { start: []const u8, kind: Extended };

/// The contracts and projects pages' statements, by their opening words.
const pages_known = [_]Known{
    .{ .start = "SELECT c.character_id, c.name, tok.scopes AS contract_held, EXISTS", .kind = .contracts_who },
    .{ .start = "SELECT c.character_id, c.name, tok.scopes AS project_held, EXISTS", .kind = .projects_who },
    .{ .start = "WITH mine AS (SELECT character_id, name, corporation_id FROM characters WHERE user_id = $1", .kind = .contract_rows },
    .{ .start = "SELECT p.corporation_id, (SELECT n.name FROM eve_names n WHERE n.id = p.corporation_id), p.name", .kind = .project_rows },
    .{ .start = "WITH me AS (SELECT EXISTS (SELECT 1 FROM fleet_commanders fc WHERE fc.user_id = $1) AS row_given", .kind = .fleets_page },
    .{ .start = "WITH me AS (SELECT (EXISTS (SELECT 1 FROM fleet_commanders fc", .kind = .fleets_ask },
    .{ .start = "WITH ok AS (SELECT EXISTS (SELECT 1 FROM characters ac", .kind = .fleets_commander },
    .{ .start = stand_in_shopping.starts[0][0], .kind = stand_in_shopping.starts[0][1] },
    .{ .start = stand_in_shopping.starts[1][0], .kind = stand_in_shopping.starts[1][1] },
    .{ .start = stand_in_shopping.starts[2][0], .kind = stand_in_shopping.starts[2][1] },
    .{ .start = stand_in_shopping.starts[3][0], .kind = stand_in_shopping.starts[3][1] },
    .{ .start = stand_in_shopping.starts[4][0], .kind = stand_in_shopping.starts[4][1] },
    .{ .start = stand_in_shopping.starts[5][0], .kind = stand_in_shopping.starts[5][1] },
    .{ .start = stand_in_shopping.starts[6][0], .kind = stand_in_shopping.starts[6][1] },
    .{ .start = stand_in_shopping.starts[7][0], .kind = stand_in_shopping.starts[7][1] },
    .{ .start = stand_in_shopping.starts[8][0], .kind = stand_in_shopping.starts[8][1] },
    .{ .start = stand_in_shopping.starts[9][0], .kind = stand_in_shopping.starts[9][1] },
    .{ .start = stand_in_shopping.starts[10][0], .kind = stand_in_shopping.starts[10][1] },
};

/// The stockpiles' statements, matched first: an add's start runs past the `want` that a
/// shopping list's add shares.
const stockpiles_known = [_]Known{
    .{ .start = stand_in_stockpiles.starts[0][0], .kind = stand_in_stockpiles.starts[0][1] },
    .{ .start = stand_in_stockpiles.starts[1][0], .kind = stand_in_stockpiles.starts[1][1] },
    .{ .start = stand_in_stockpiles.starts[2][0], .kind = stand_in_stockpiles.starts[2][1] },
    .{ .start = stand_in_stockpiles.starts[3][0], .kind = stand_in_stockpiles.starts[3][1] },
    .{ .start = stand_in_stockpiles.starts[4][0], .kind = stand_in_stockpiles.starts[4][1] },
    .{ .start = stand_in_stockpiles.starts[5][0], .kind = stand_in_stockpiles.starts[5][1] },
    .{ .start = stand_in_stockpiles.starts[6][0], .kind = stand_in_stockpiles.starts[6][1] },
    .{ .start = stand_in_stockpiles.starts[7][0], .kind = stand_in_stockpiles.starts[7][1] },
    .{ .start = stand_in_stockpiles.starts[8][0], .kind = stand_in_stockpiles.starts[8][1] },
    .{ .start = stand_in_stockpiles.starts[9][0], .kind = stand_in_stockpiles.starts[9][1] },
    .{ .start = stand_in_stockpiles.starts[10][0], .kind = stand_in_stockpiles.starts[10][1] },
    .{ .start = stand_in_stockpiles.starts[11][0], .kind = stand_in_stockpiles.starts[11][1] },
    .{ .start = stand_in_stockpiles.starts[12][0], .kind = stand_in_stockpiles.starts[12][1] },
    .{ .start = stand_in_stockpiles.starts[13][0], .kind = stand_in_stockpiles.starts[13][1] },
    .{ .start = stand_in_stockpiles.starts[14][0], .kind = stand_in_stockpiles.starts[14][1] },
    .{ .start = stand_in_stockpiles.starts[15][0], .kind = stand_in_stockpiles.starts[15][1] },
    .{ .start = stand_in_stockpiles.starts[16][0], .kind = stand_in_stockpiles.starts[16][1] },
};

/// What the Parse with SQL `text` asks, by the statement's opening words.
fn extendedOf(text: []const u8) Extended {
    const known = [_]Known{
        .{ .start = "SELECT coalesce(max(version), 0)::int4, count(*)::int8, (SELECT min(m.version) FROM schema_migrations", .kind = .migration_read },
        .{ .start = "SELECT coalesce(max(version), 0)::int4, coalesce((SELECT pg_has_role(current_user, relowner, 'MEMBER')", .kind = .role_check },
        .{ .start = "SELECT DISTINCT key_id FROM esi_tokens", .kind = .keys_in_use },
        .{ .start = "SELECT version, key_id, nonce, tag, ciphertext FROM token_key_checks", .kind = .checks },
        .{ .start = "INSERT INTO token_key_checks", .kind = .insert_check },
        .{ .start = "SELECT character_id, version, key_id, nonce, tag, ciphertext FROM esi_tokens", .kind = .sweep_batch },
        .{ .start = "SELECT user_id, confirmed_version, confirmed_key_id, confirmed_nonce, confirmed_tag, confirmed_ciphertext FROM contact_addresses", .kind = .sweep_batch },
        .{ .start = "SELECT user_id, pending_version, pending_key_id, pending_nonce, pending_tag, pending_ciphertext FROM contact_addresses", .kind = .sweep_batch },
        .{ .start = "SELECT user_id, version, key_id, nonce, tag, ciphertext FROM alert_hooks", .kind = .sweep_batch },
        .{ .start = "SELECT character_id FROM characters WHERE affiliation_due_at <= now()", .kind = .due_affiliations },
        .{ .start = "SELECT id FROM eve_names WHERE due_at <= now()", .kind = .due_names },
        .{ .start = "WITH stale AS (UPDATE alerts SET posting = false", .kind = .due_hooks },
        .{ .start = "SELECT user_id, owner_hash FROM characters WHERE character_id = $1", .kind = .find_character },
        .{ .start = "WITH created AS (INSERT INTO users", .kind = .create_user },
        .{ .start = "WITH linked AS (INSERT INTO characters", .kind = .link_alt },
        .{ .start = "WITH gone AS (DELETE FROM characters WHERE character_id = $1 AND owner_hash = $2 AND user_id = $3", .kind = .unlink },
        .{ .start = "WITH named AS (UPDATE users SET main_character_id = coalesce(main_character_id, $2)", .kind = .name_main },
        .{ .start = "WITH stored AS (INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)", .kind = .store_token },
        .{ .start = "SELECT c.character_id, c.name, coalesce(c.character_id = u.main_character_id, false), c.label, coalesce(t.scopes, 0)", .kind = .list_characters },
        .{ .start = "SELECT c.character_id, c.name, c.label, c.corporation_id, (SELECT n.name FROM eve_names n", .kind = .my_characters },
        .{ .start = "SELECT 1::int2, k.skill_id, n.name", .kind = .my_detail },
        .{ .start = "SELECT p.skill_id::int8, p.level, coalesce(p.goal_type_id, 0)::int8", .kind = .my_plan },
        .{ .start = "WITH RECURSIVE own AS (SELECT character_id, name FROM characters WHERE user_id = $1 AND character_id = $2 FOR UPDATE), seed", .kind = .plan_add },
        .{ .start = "WITH RECURSIVE own AS (SELECT character_id, name FROM characters WHERE user_id = $1 AND character_id = $2 FOR UPDATE), gone", .kind = .plan_remove },
        .{ .start = "SELECT c.character_id, c.name, tok.scopes, EXISTS", .kind = .inventory_who },
        .{ .start = "WITH sn AS (SELECT DISTINCT ON (k.structure_id) k.structure_id, k.name", .kind = .inventory_rows },
        .{ .start = "SELECT grp::int2, coalesce(character_id, 0)::int8, spot, worth::text", .kind = .inventory_sums },
        .{ .start = "SELECT c.character_id, c.name, tok.scopes AS held, EXISTS", .kind = .planets_who },
        .{ .start = "SELECT l.kind::int2, col.character_id, col.planet_id", .kind = .planets_lines },
        .{ .start = "SELECT c.character_id, c.name, c.label, tok.scopes, u.timezone, uf.reads, uf.jobs", .kind = .industry_who },
        .{ .start = "SELECT j.character_id, j.activity, j.status, coalesce(j.product_type_id", .kind = .industry_jobs },
        .{ .start = "SELECT c.character_id, c.name, tok.scopes, (SELECT concat(EXISTS", .kind = .today_needs },
        .{ .start = "SELECT c.character_id, c.name, tok.scopes AS den_held, EXISTS", .kind = .dens_who },
        .{ .start = "SELECT l.kind::int2, l.character_id, l.den_id", .kind = .dens_lines },
        .{ .start = "SELECT 0::int2, u.timezone, u.alerts_seen_id", .kind = .notes_read },
        .{ .start = "WITH before AS (SELECT kind, email, discord FROM alert_choices WHERE user_id = $1", .kind = .alerts_choose },
        .{ .start = "UPDATE users SET alerts_seen_id = greatest(alerts_seen_id, $2)", .kind = .alerts_seen },
        .{ .start = "UPDATE characters SET label = $3 WHERE user_id = $1 AND character_id = $2", .kind = .set_label },
        .{ .start = "WITH dropped AS (DELETE FROM user_features WHERE user_id = $1", .kind = .set_features },
        .{ .start = "WITH gone AS (DELETE FROM esi_tokens t USING characters c", .kind = .remove_access },
        .{ .start = "UPDATE users u SET main_character_id = c.character_id FROM characters c", .kind = .choose_main },
        .{ .start = "WITH owner AS (SELECT main_character_id FROM users WHERE id = $1 FOR NO KEY UPDATE) DELETE", .kind = .remove_character },
        .{ .start = "SELECT u.timezone, u.availability, extract(epoch FROM u.last_login_at)", .kind = .read_account },
        .{ .start = "SELECT u.timezone, u.availability IS NOT NULL, EXISTS (SELECT 1 FROM contact_addresses", .kind = .read_setup },
        .{ .start = "UPDATE users SET timezone = $2, availability = $3 WHERE id = $1 RETURNING id", .kind = .save_account },
        .{ .start = "SELECT extract(epoch FROM leave_start)::int8 AS leave_start, extract(epoch FROM leave_end)::int8 AS leave_end, leave_note FROM users WHERE id = $1", .kind = .read_leave },
        .{ .start = "UPDATE users SET leave_start = to_timestamp($2), leave_end = to_timestamp($3), leave_note = $4 WHERE id = $1 RETURNING id", .kind = .save_leave },
        .{ .start = "INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) VALUES ($1, $2, $3, $4) RETURNING id", .kind = .append_audit },
        .{ .start = "SELECT c.name, (SELECT count(*) FROM characters a WHERE a.user_id = u.id), extract(epoch FROM u.leave_start)::int8", .kind = .list_leaves },
        .{ .start = "WITH people AS (SELECT u.id, m.name AS main, n.name AS corporation, u.last_login_at", .kind = .list_inactive },
        .{ .start = "WITH asked AS (SELECT $4::int8 AS who), people AS (SELECT u.id", .kind = .checkin_candidates },
        .{ .start = "WITH admitted AS (SELECT checkin_admit($9, $1) AS who), mail_queued AS (INSERT INTO mail_queue", .kind = .checkin_queue },
        .{ .start = "SELECT u.timezone, u.availability, c.name, extract(epoch FROM u.leave_start)::int8, extract(epoch FROM u.leave_end)::int8 FROM users u JOIN characters c ON c.user_id = u.id AND c.character_id = u.main_character_id ORDER BY u.timezone NULLS LAST, u.id", .kind = .list_availability },
        .{ .start = "SELECT confirmed_version, confirmed_key_id, confirmed_nonce, confirmed_tag, confirmed_ciphertext, pending_version", .kind = .read_contact },
        .{ .start = "WITH contact_admitted AS (SELECT contact_admit($1) AS who), mail_queued AS (INSERT INTO mail_queue", .kind = .set_contact },
        .{ .start = "SELECT pending_token_hash, pending_nonce, pending_ends_at > now() FROM contact_addresses", .kind = .read_pending },
        .{ .start = "WITH before AS (SELECT user_id, confirmed_version IS NOT NULL AS had FROM contact_addresses", .kind = .confirm_contact },
        .{ .start = "WITH contact_removed AS (UPDATE contact_addresses SET confirmed_version = NULL", .kind = .remove_contact },
        .{ .start = "WITH before AS (SELECT user_id, leadership, alerts FROM contact_addresses WHERE user_id = $1 AND confirmed_version IS NOT NULL", .kind = .set_choices },
        .{ .start = "WITH before AS (SELECT user_id, leadership, alerts FROM contact_addresses WHERE user_id = $1 AND leadership FOR", .kind = .turn_off_leadership },
        .{ .start = "WITH before AS (SELECT user_id, leadership, alerts FROM contact_addresses WHERE user_id = $1 AND alerts FOR", .kind = .turn_off_alerts },
    };
    for (stockpiles_known ++ known ++ pages_known) |each| {
        if (std.mem.startsWith(u8, text, each.start)) return each.kind;
    }
    return .unknown;
}

/// The first parameter of a Bind, as a binary int2: the key ID of the token check's insert.
fn bindFirstInt2(body: []const u8) Error!i16 {
    var reader: Reader = .{ .body = body };
    _ = try reader.string(); // The portal.
    _ = try reader.string(); // The statement.
    const formats = std.mem.readInt(i16, (try reader.take(2))[0..2], .big);
    if (formats < 0 or formats > 64) return error.Malformed;
    _ = try reader.take(@as(u32, @intCast(formats)) * 2);
    const count = std.mem.readInt(i16, (try reader.take(2))[0..2], .big);
    if (count < 1) return error.Malformed;
    if (try reader.int32() != 2) return error.Malformed;
    const value = std.mem.readInt(i16, (try reader.take(2))[0..2], .big);
    assert(reader.position <= body.len);
    return value;
}

/// A Bind's parameter values, each its bytes or null for NULL, up to `values.len`; returns
/// how many it holds. The values point into `body`.
pub fn bindValues(body: []const u8, values: []?[]const u8) Error!u32 {
    assert(values.len > 0);
    var reader: Reader = .{ .body = body };
    _ = try reader.string(); // The portal.
    _ = try reader.string(); // The statement.
    const formats = std.mem.readInt(i16, (try reader.take(2))[0..2], .big);
    if (formats < 0 or formats > 64) return error.Malformed;
    _ = try reader.take(@as(u32, @intCast(formats)) * 2);
    const count = std.mem.readInt(i16, (try reader.take(2))[0..2], .big);
    if (count < 0 or count > values.len) return error.Malformed;
    for (values[0..@intCast(count)]) |*value| {
        const length = std.mem.readInt(i32, (try reader.take(4))[0..4], .big);
        value.* = if (length < 0) null else try reader.take(@intCast(length));
    }
    assert(reader.position <= body.len);
    assert(count <= values.len);
    return @intCast(count);
}

/// Parameters a statement binds at most (the inventory page's ten, src/users/inventory.zig), and
/// the bytes each may hold: 240, a leave's note or a group's description at its longest,
/// the longest text a statement binds, and a few past it, so the checks below are what
/// refuse one too long.
pub const bound_max: u32 = 10;
pub const bound_size_max: u32 = 248;
/// Migration 7's limits (users/leave.zig): a leave's longest run in seconds and its note's
/// longest in bytes. Copies, since the stand-in builds as a module of its own; the leave
/// tests check they agree.
pub const leave_seconds_max: i64 = 365 * 24 * 60 * 60;
pub const leave_note_size_max: u32 = 240;
pub const leave_time_max: i64 = 253_402_300_799;
/// The do-not-kick list's window and its rows (src/admin/leave_list.zig), repeated for the
/// same reason.
pub const leave_list_days_ahead: i64 = 14;
pub const leave_list_rows_max: u32 = 128;
/// Who hasn't been seen's rows a page (src/admin/inactivity.zig), repeated for the same
/// reason; its test checks they agree.
pub const inactive_rows_max: u32 = 100;
/// The token store's parameters, and the longest ciphertext it keeps: the token module's
/// `token_size_max`, which this file can't import (a test in src/users/link.zig checks they match).
pub const store_parameters: u32 = 9;
pub const token_bytes_max: u32 = 512;
/// Characters one user may have, as constants.zig sets it. A copy, since the stand-in builds
/// as a module of its own; the users tests check the two agree.
pub const characters_per_user_max: u32 = 256;
/// The SQLSTATE migration 3's trigger raises for a user at the cap (users/root.zig).
pub const characters_full_sqlstate = "UC001";
/// Migration 10's limits and refusal (src/users/contact.zig): copies, since the stand-in
/// builds as a module of its own; the contact tests check they agree.
pub const contact_address_size_max: u32 = 254;
pub const contact_confirmations_max: u8 = 3;
pub const contact_confirmations_sqlstate = "UE001";
/// The emails one person is queued a day (src/constants.zig), a copy for the same reason.
pub const mail_per_user_daily_max: u8 = 10;
/// The mail queue's longest sealed message (src/mail/message.zig), a copy for the same reason.
pub const mail_message_size_max: u32 = 1 + contact_address_size_max + 1 + 120 + 2 + 8 * 1024;

/// The users and characters the login's statements read and write, shared by every
/// connection to one stand-in database. A user's main of 0 is NULL; an ID of 0 is a free
/// row.
pub const Users = struct {
    pub const users_max: u32 = 16;
    pub const characters_max: u32 = 32;

    /// A contact address, sealed as the app bound it.
    pub const SealedAddress = struct {
        version: i16 = 0,
        key_id: i16 = 0,
        nonce: [24]u8 = @splat(0),
        tag: [16]u8 = @splat(0),
        ciphertext: [contact_address_size_max]u8 = @splat(0),
        len: u16 = 0,
    };

    /// A queued email as a set binds it.
    pub const SealedMail = struct {
        kind: i16 = 0,
        key_id: i16 = 0,
        nonce: [24]u8 = @splat(0),
        tag: [16]u8 = @splat(0),
        ciphertext: [mail_message_size_max]u8 = @splat(0),
        len: u16 = 0,
    };

    /// A person's contact email row: each address as bound, the pending token's hash,
    /// whether its link still works (a test ends it by hand), and the day's confirmations.
    pub const Contact = struct {
        user: i64 = 0,
        confirmed: ?SealedAddress = null,
        pending: ?SealedAddress = null,
        hash: [32]u8 = @splat(0),
        live: bool = false,
        confirmations: u8 = 0,
        /// Emails queued for this person today, as `mail_days` counts them.
        mails: u8 = 0,
        /// The two email choices, as migration 13 keeps them.
        leadership: bool = false,
        alerts: bool = false,
    };

    pub fn contactRow(store: *Users, user: i64) ?*Contact {
        assert(user > 0);
        for (&store.contacts) |*row| {
            if (row.user == user) return row;
        }
        return null;
    }

    pub const User = struct {
        id: i64 = 0,
        main: i64 = 0,
        /// The chosen features as a set (migration 15's `user_features`).
        features: i64 = 0,
        /// The chosen alert kinds as a set (migration 24's `alert_choices`); the stand-in
        /// keeps no alerts.
        alert_kinds: i64 = 0,
        /// The kinds also by email, within `alert_kinds`.
        alert_emails: i64 = 0,
        /// The kinds also to Discord, within `alert_kinds`.
        alert_discord: i64 = 0,
        /// The timezone and availability as stored (migration 6); null is NULL.
        timezone: [bound_size_max]u8 = undefined,
        timezone_len: ?u8 = null,
        availability: [bound_size_max]u8 = undefined,
        availability_len: ?u8 = null,
        /// The leave as stored (migration 7), in UTC seconds; null is NULL.
        leave_start: ?i64 = null,
        leave_end: ?i64 = null,
        leave_note: [bound_size_max]u8 = undefined,
        leave_note_len: ?u8 = null,
        /// The last login here and the last check-in (migration 19), in UTC seconds.
        last_login: ?i64 = null,
        last_checkin: ?i64 = null,
        /// The check-ins this person sent on day `checkins_day` (days since 1970, UTC).
        checkins_day: i64 = -1,
        checkins: u8 = 0,

        /// The stored timezone, or null for NULL.
        pub fn timezoneSlice(user: *const User) ?[]const u8 {
            assert(user.id > 0);
            const len = user.timezone_len orelse return null;
            assert(len <= bound_size_max);
            return user.timezone[0..len];
        }

        /// The stored leave note, or null for NULL.
        pub fn leaveNoteSlice(user: *const User) ?[]const u8 {
            assert(user.id > 0);
            const len = user.leave_note_len orelse return null;
            assert(len <= bound_size_max);
            return user.leave_note[0..len];
        }

        /// The stored availability, or null for NULL.
        pub fn availabilitySlice(user: *const User) ?[]const u8 {
            assert(user.id > 0);
            const len = user.availability_len orelse return null;
            assert(len <= bound_size_max);
            return user.availability[0..len];
        }
    };
    pub const Character = struct {
        id: i64 = 0,
        user: i64 = 0,
        owner: [bound_size_max]u8 = undefined,
        owner_len: u8 = 0,
        name: [bound_size_max]u8 = undefined,
        name_len: u8 = 0,
        label: [bound_size_max]u8 = undefined,
        /// Null when the character has no label (migration 5's NULL).
        label_len: ?u8 = null,

        /// The label, or null when it has none.
        pub fn labelSlice(character: *const Character) ?[]const u8 {
            assert(character.id > 0);
            const len = character.label_len orelse return null;
            assert(len > 0 and len <= bound_size_max);
            return character.label[0..len];
        }

        pub fn ownerSlice(character: *const Character) []const u8 {
            assert(character.id > 0);
            return character.owner[0..character.owner_len];
        }

        pub fn nameSlice(character: *const Character) []const u8 {
            assert(character.id > 0);
            return character.name[0..character.name_len];
        }
    };

    /// A character's sealed refresh token: one per character, as `esi_tokens`'s key keeps.
    pub const Token = struct {
        character: i64 = 0,
        version: i16 = 0,
        key_id: i16 = 0,
        nonce: [24]u8 = undefined,
        tag: [16]u8 = undefined,
        ciphertext: [token_bytes_max]u8 = undefined,
        len: u16 = 0,
        /// The scopes the token holds, as the `scopes` column keeps them.
        scopes: i64 = 0,
        /// The user a store was for, kept only in the bound values.
        user: i64 = 0,
        /// Stores into this row so far, replacements included.
        stores: u32 = 0,

        pub fn ciphertextSlice(token: *const Token) []const u8 {
            assert(token.character > 0);
            assert(token.len > 0 and token.len <= token_bytes_max);
            return token.ciphertext[0..token.len];
        }
    };

    /// Characters one user may have: past it, `LinkAlt` is refused with the cap trigger's
    /// SQLSTATE (migration 3). Tests lower it, since the store holds far fewer rows.
    characters_per_user: u32 = characters_per_user_max,
    next_user: i64 = 1,
    /// The next `ListCharacters` is refused as canceled (57014), once.
    refuse_list: bool = false,
    /// The next `ChooseMain` is refused as canceled (57014), once.
    refuse_choose: bool = false,
    /// The next `RemoveCharacter` is refused as canceled (57014), once.
    refuse_remove: bool = false,
    /// The next `SetLabel` is refused as canceled (57014), once.
    refuse_label: bool = false,
    /// The next `SetFeatures` or `RemoveAccess` is refused as canceled (57014), once.
    refuse_features: bool = false,
    /// The next `SaveAccount` is refused as canceled (57014), once.
    refuse_account: bool = false,
    /// The next `ReadSetup` is refused as canceled (57014), once.
    refuse_setup: bool = false,
    /// The next front page list's read (src/users/today.zig) is refused as canceled
    /// (57014), once.
    refuse_today: bool = false,
    /// The next `SaveLeave` is refused as canceled (57014), once.
    refuse_leave: bool = false,
    /// The next audit log entry is refused as canceled (57014), once.
    refuse_audit: bool = false,
    /// The next admin page's read (the do-not-kick list or the availability overview) is
    /// refused as canceled (57014), once.
    refuse_view: bool = false,
    /// Audit log entries written, and the actor, subject (0 for none) and action of the last.
    audits: u32 = 0,
    audit_actor: i64 = 0,
    audit_subject: i64 = 0,
    audit_action: [bound_size_max]u8 = undefined,
    audit_action_len: u8 = 0,
    /// The last entry's detail, its first `audit_detail.len` bytes at most.
    audit_detail: [64]u8 = undefined,
    audit_detail_len: u8 = 0,
    /// The shopping lists and their things (migration 39).
    shopping: stand_in_shopping.Store = .{},
    /// The stockpiles, their things and ticked characters (migration 40).
    stockpiles: stand_in_stockpiles.Store = .{},
    users: [users_max]User = @splat(.{}),
    characters: [characters_max]Character = @splat(.{}),
    /// The contact email rows (migration 10), one per user who asked; `user` 0 is free.
    contacts: [users_max]Contact = @splat(.{}),
    /// What `now()` is for the statements that read it (the check-ins), UTC seconds.
    clock: i64 = 1_797_940_800,
    /// Confirmation emails queued, as `mail_admit` let them in.
    contact_mails: u32 = 0,
    /// The next contact statement is refused with this SQLSTATE, once.
    contact_refusal: ?*const [5]u8 = null,
    /// The last confirmation email queued, sealed as bound, so a test can open its link.
    last_mail: SealedMail = .{},

    tokens: [characters_max]Token = @splat(.{}),
    /// When set, every token store is refused with this SQLSTATE: a failing store.
    token_refusal: ?*const [5]u8 = null,

    /// The character `id`, which must exist, read only.
    pub fn characterRowConst(self: *const Users, id: i64) ?*const Character {
        assert(id > 0);
        for (&self.characters) |*row| if (row.id == id) {
            assert(row.user > 0);
            return row;
        };
        return null;
    }

    /// Whether user `a` comes before `b` on the do-not-kick list: by the leave's end, then
    /// by the main's name byte for byte, then by ID.
    /// Who hasn't been seen's order: never seen first, then longest unseen, then by main's
    /// name byte for byte, then by ID.
    pub fn unseenBefore(self: *const Users, a: *const User, b: *const User) bool {
        assert(a.main > 0 and b.main > 0);
        assert(a.id != b.id);
        if ((a.last_login == null) != (b.last_login == null)) return a.last_login == null;
        if (a.last_login != null and a.last_login.? != b.last_login.?) return a.last_login.? < b.last_login.?;
        const a_name = self.characterRowConst(a.main).?.nameSlice();
        const b_name = self.characterRowConst(b.main).?.nameSlice();
        return switch (std.mem.order(u8, a_name, b_name)) {
            .lt => true,
            .gt => false,
            .eq => a.id < b.id,
        };
    }

    pub fn leaveBefore(self: *const Users, a: *const User, b: *const User) bool {
        assert(a.leave_end != null and b.leave_end != null);
        assert(a.main > 0 and b.main > 0);
        if (a.leave_end.? != b.leave_end.?) return a.leave_end.? < b.leave_end.?;
        const a_name = self.characterRowConst(a.main).?.nameSlice();
        const b_name = self.characterRowConst(b.main).?.nameSlice();
        return switch (std.mem.order(u8, a_name, b_name)) {
            .lt => true,
            .gt => false,
            .eq => a.id < b.id,
        };
    }

    pub fn userRow(self: *Users, id: i64) ?*User {
        assert(id > 0);
        for (&self.users) |*row| if (row.id == id) return row;
        return null;
    }

    pub fn userRowConst(self: *const Users, id: i64) ?*const User {
        assert(id > 0);
        for (&self.users) |*row| if (row.id == id) return row;
        return null;
    }

    pub fn characterRow(self: *Users, id: i64) ?*Character {
        assert(id > 0);
        for (&self.characters) |*row| if (row.id == id) return row;
        return null;
    }

    pub fn tokenRowConst(self: *const Users, character: i64) ?*const Token {
        assert(character > 0);
        for (&self.tokens) |*row| if (row.character == character) {
            assert(row.len > 0 and row.stores > 0);
            return row;
        };
        return null;
    }

    pub fn tokenRow(self: *Users, character: i64) ?*Token {
        assert(character > 0);
        for (&self.tokens) |*row| if (row.character == character) {
            assert(row.len > 0 and row.stores > 0);
            return row;
        };
        return null;
    }

    /// Token rows held.
    pub fn tokenCount(self: *const Users) u32 {
        var count: u32 = 0;
        for (self.tokens) |row| count += @intFromBool(row.character > 0);
        assert(count <= characters_max);
        // A token goes with its character: never more tokens than characters.
        var characters: u32 = 0;
        for (self.characters) |row| characters += @intFromBool(row.id > 0);
        assert(count <= characters);
        return count;
    }

    /// Characters linked to `id`.
    pub fn countOf(self: *const Users, id: i64) u32 {
        assert(id > 0);
        var count: u32 = 0;
        for (self.characters) |row| count += @intFromBool(row.id > 0 and row.user == id);
        // A user with characters exists: the foreign key.
        assert(count == 0 or self.userRowConst(id) != null);
        return count;
    }

    /// Whether user `id` has as many characters as the cap's trigger allows.
    pub fn full(self: *const Users, id: i64) bool {
        assert(id > 0);
        assert(self.characters_per_user > 0 and self.characters_per_user <= characters_per_user_max);
        return self.countOf(id) >= self.characters_per_user;
    }

    /// Whether a free user row and a free character row are both left.
    pub fn hasRoom(self: *const Users) bool {
        var users_free: u32 = 0;
        for (self.users) |row| users_free += @intFromBool(row.id == 0);
        var characters_free: u32 = 0;
        for (self.characters) |row| characters_free += @intFromBool(row.id == 0);
        assert(users_free <= users_max and characters_free <= characters_max);
        return users_free > 0 and characters_free > 0;
    }

    pub fn newUser(self: *Users, main: i64) ?i64 {
        assert(main > 0);
        const row = for (&self.users) |*row| {
            if (row.id == 0) break row;
        } else return null;
        row.* = .{ .id = self.next_user, .main = main };
        self.next_user += 1;
        assert(self.next_user > row.id);
        return row.id;
    }

    pub fn link(self: *Users, id: i64, owner_of: i64, owner: []const u8, name: []const u8) bool {
        assert(id > 0 and owner_of > 0);
        assert(owner.len <= bound_size_max and name.len <= bound_size_max);
        const row = for (&self.characters) |*row| {
            if (row.id == 0) break row;
        } else return false;
        row.* = .{ .id = id, .user = owner_of, .owner_len = @intCast(owner.len), .name_len = @intCast(name.len) };
        @memcpy(row.owner[0..owner.len], owner);
        @memcpy(row.name[0..name.len], name);
        return true;
    }

    /// Deletes a character. When it was its user's main, their remaining character that
    /// comes first by name, byte for byte, then by ID, becomes the main, as `Unlink` does;
    /// with none left, the main is NULL, as the foreign key's ON DELETE SET NULL leaves it.
    pub fn unlink(self: *Users, row: *Character) void {
        assert(row.id > 0);
        const owner_of = row.user;
        const id = row.id;
        // The token row goes with its character: the foreign key's ON DELETE CASCADE.
        if (self.tokenRow(id)) |token| token.* = .{};
        row.* = .{};
        if (self.userRow(owner_of)) |owner| {
            if (owner.main == id) owner.main = self.firstByName(owner_of);
        }
        assert(self.characterRow(id) == null);
        assert(self.tokenRow(id) == null);
    }

    /// The ID of user `owner_of`'s character first by name, byte for byte, then by ID; 0
    /// when they have none.
    fn firstByName(self: *Users, owner_of: i64) i64 {
        assert(owner_of > 0);
        var first: ?*const Character = null;
        for (&self.characters) |*row| {
            if (row.id == 0 or row.user != owner_of) continue;
            const best = first orelse {
                first = row;
                continue;
            };
            const order = std.mem.order(u8, row.nameSlice(), best.nameSlice());
            if (order == .lt or (order == .eq and row.id < best.id)) first = row;
        }
        const found = first orelse return 0;
        // No character of theirs sorts before the one found.
        for (&self.characters) |*row| {
            if (row.id == 0 or row.user != owner_of) continue;
            assert(std.mem.order(u8, found.nameSlice(), row.nameSlice()) != .gt);
        }
        return found.id;
    }

    /// Labels character `id`, which must be linked, as `SetLabel` would: for a test's setup.
    pub fn setLabel(self: *Users, id: i64, label: []const u8) void {
        assert(label.len > 0 and label.len <= bound_size_max);
        const row = self.characterRow(id).?;
        @memcpy(row.label[0..label.len], label);
        row.label_len = @intCast(label.len);
        assert(std.mem.eql(u8, row.labelSlice().?, label));
    }

    /// Stores a token row for character `id`, as a login's store would: for a test to see
    /// it go with its character.
    pub fn plantToken(self: *Users, id: i64) void {
        assert(id > 0 and self.characterRow(id) != null);
        assert(self.tokenRow(id) == null);
        const row = for (&self.tokens) |*free| {
            if (free.character == 0) break free;
        } else unreachable; // A token row per character row: one is free.
        row.* = .{ .character = id, .len = 1, .stores = 1 };
        assert(self.tokenRow(id) != null);
    }
};

pub const StandIn = struct {
    options: Options,
    /// The schema's version, shared by every connection to the same stand-in database.
    schema: *u32,
    state: State = .startup,
    /// client-first-message-bare, then server-first, kept for the signatures.
    first_bare: [scram_size_max]u8 = undefined,
    first_bare_length: u32 = 0,
    server_first: [scram_size_max]u8 = undefined,
    server_first_length: u32 = 0,
    /// Logins and queries answered, for the caller's checks.
    logins: u32 = 0,
    queries: u32 = 0,
    /// The extended query the last Parse named, answered on its Sync, and the key ID the
    /// token check's insert bound.
    extended: Extended = .unknown,
    bound_key_id: i16 = -1,
    /// The login's statements' store, if this database keeps one, and the values the last
    /// Bind of one of them named.
    users: ?*Users = null,
    bound: [bound_max][bound_size_max]u8 = undefined,
    bound_len: [bound_max]?u8 = @splat(null),
    /// The group statements' store, if this database keeps one (with `users`), and the
    /// action the last Parse of one named.
    groups: ?*Groups = null,
    group_action: GroupAction = .create,
    group_read: GroupRead = .groups,
    /// The last token store's Bind, for its Sync; `character` is 0 when none is waiting.
    bound_token: Users.Token = .{},
    /// The last contact statement's Bind: its user, and the address and hash a set binds
    /// or the nonce a confirmation does.
    bound_contact: ContactBound = .{},
    bound_checkin: stand_in_checkin.CheckinBound = .{},

    pub fn init(options: Options, schema: *u32) StandIn {
        assert(options.password.len > 0 and options.user.len > 0);
        assert(options.iterations >= 4096);
        return .{ .options = options, .schema = schema };
    }

    /// Answers every whole message at the front of `input` into `out`, and returns the
    /// bytes it took. After a FATAL answer it takes everything and answers nothing.
    pub fn feed(self: *StandIn, input: []const u8, out: *Output) Error!u32 {
        assert(out.open_at == null);
        var taken: u32 = 0;
        // Each message is at least four bytes long.
        var messages: u32 = 0;
        while (messages <= input.len / 4) : (messages += 1) {
            if (self.state == .closed) return @intCast(input.len);
            const rest = input[taken..];
            const size = try messageSize(rest, self.state == .startup) orelse break;
            try self.answer(rest[0..size], out);
            taken += size;
        }
        assert(taken <= input.len);
        return taken;
    }

    fn answer(self: *StandIn, whole: []const u8, out: *Output) Error!void {
        assert(whole.len >= 4);
        assert(self.state != .closed);
        switch (self.state) {
            .startup => return self.startup(whole[4..], out),
            .sasl_initial => return self.saslInitial(whole, out),
            .sasl_response => return self.saslResponse(whole, out),
            .ready => return self.query(whole, out),
            .closed => unreachable,
        }
    }

    fn startup(self: *StandIn, body: []const u8, out: *Output) Error!void {
        assert(self.state == .startup);
        if (body.len < 5) return error.Malformed;
        if (std.mem.readInt(i32, body[0..4], .big) != protocol_version) return error.Malformed;
        var user: []const u8 = "";
        var database: []const u8 = "";
        var reader: Reader = .{ .body = body[4..] };
        var pairs: u32 = 0;
        while (pairs < 16) : (pairs += 1) {
            const name = try reader.string();
            if (name.len == 0) break;
            const value = try reader.string();
            if (std.mem.eql(u8, name, "user")) user = value;
            if (std.mem.eql(u8, name, "database")) database = value;
        }
        if (!std.mem.eql(u8, user, self.options.user) or !std.mem.eql(u8, database, self.options.database)) {
            return self.fatal(out, "28000", "role or database does not exist");
        }
        try out.message('R', "\x00\x00\x00\x0aSCRAM-SHA-256\x00\x00");
        self.state = .sasl_initial;
        assert(pairs <= 16);
    }

    fn saslInitial(self: *StandIn, whole: []const u8, out: *Output) Error!void {
        assert(self.state == .sasl_initial);
        if (whole[0] != 'p') return error.Malformed;
        var reader: Reader = .{ .body = whole[5..] };
        if (!std.mem.eql(u8, try reader.string(), "SCRAM-SHA-256")) return error.Malformed;
        const length = try reader.int32();
        const first = try reader.take(length);
        // "n,,n=<user>,r=<nonce>": no channel binding, and the user from the startup message.
        if (!std.mem.startsWith(u8, first, "n,,") or first.len - 3 > scram_size_max) return error.Malformed;
        const bare = first[3..];
        const nonce_at = std.mem.find(u8, bare, ",r=") orelse return error.Malformed;
        const client_nonce = bare[nonce_at + 3 ..];
        @memcpy(self.first_bare[0..bare.len], bare);
        self.first_bare_length = @intCast(bare.len);
        var salt_text: [base64.Encoder.calcSize(16)]u8 = undefined;
        _ = base64.Encoder.encode(&salt_text, &self.options.salt);
        const server_first = std.fmt.bufPrint(&self.server_first, "r={s}{s},s={s},i={d}", .{
            client_nonce, self.options.server_nonce, salt_text, self.options.iterations,
        }) catch return error.Malformed;
        self.server_first_length = @intCast(server_first.len);
        try out.begin('R');
        try out.int(i32, 11);
        try out.bytes(server_first);
        out.finish();
        self.state = .sasl_response;
        assert(self.server_first_length > self.first_bare_length - nonce_at);
    }

    fn saslResponse(self: *StandIn, whole: []const u8, out: *Output) Error!void {
        assert(self.state == .sasl_response);
        if (whole[0] != 'p') return error.Malformed;
        const final = whole[5..];
        const proof_at = std.mem.find(u8, final, ",p=") orelse return error.Malformed;
        const without_proof = final[0..proof_at];
        var proof: [key_size]u8 = undefined;
        const proof_text = final[proof_at + 3 ..];
        if (proof_text.len != base64.Encoder.calcSize(key_size)) return error.Malformed;
        base64.Decoder.decode(&proof, proof_text) catch return error.Malformed;
        var auth_buffer: [3 * scram_size_max]u8 = undefined;
        const auth_message = std.fmt.bufPrint(&auth_buffer, "{s},{s},{s}", .{
            self.first_bare[0..self.first_bare_length], self.server_first[0..self.server_first_length], without_proof,
        }) catch return error.Malformed;
        const keys = self.signatures(auth_message);
        if (!std.mem.eql(u8, &proof, &keys.proof)) return self.fatal(out, "28P01", "password authentication failed");
        var signature_text: [base64.Encoder.calcSize(key_size)]u8 = undefined;
        _ = base64.Encoder.encode(&signature_text, &keys.server_signature);
        try out.begin('R');
        try out.int(i32, 12);
        try out.bytes("v=");
        try out.bytes(&signature_text);
        out.finish();
        try out.message('R', "\x00\x00\x00\x00");
        try out.message('S', "server_version\x0018.1\x00");
        try out.message('K', "\x00\x00\x00\x2a\x00\x00\x00\x07");
        try out.ready();
        self.state = .ready;
        self.logins += 1;
        assert(self.logins > 0);
    }

    const Keys = struct { proof: [key_size]u8, server_signature: [key_size]u8 };

    /// The proof the client must send for `auth_message`, and the signature the server
    /// answers with (RFC 5802).
    fn signatures(self: *const StandIn, auth_message: []const u8) Keys {
        assert(auth_message.len > 0);
        assert(self.options.iterations >= 4096);
        var salted: [key_size]u8 = undefined;
        if (self.options.salted) |worked_out| salted = worked_out.* else saltedPassword(&self.options, &salted);
        var client_key: [key_size]u8 = undefined;
        HmacSha256.create(&client_key, "Client Key", &salted);
        var stored_key: [key_size]u8 = undefined;
        Sha256.hash(&client_key, &stored_key, .{});
        var client_signature: [key_size]u8 = undefined;
        HmacSha256.create(&client_signature, auth_message, &stored_key);
        var keys: Keys = undefined;
        for (&keys.proof, client_key, client_signature) |*byte, key, signature| byte.* = key ^ signature;
        var server_key: [key_size]u8 = undefined;
        HmacSha256.create(&server_key, "Server Key", &salted);
        HmacSha256.create(&keys.server_signature, auth_message, &server_key);
        assert(!std.mem.eql(u8, &keys.proof, &keys.server_signature));
        return keys;
    }

    fn query(self: *StandIn, whole: []const u8, out: *Output) Error!void {
        assert(self.state == .ready);
        assert(whole.len >= 5);
        switch (whole[0]) {
            'Q' => {
                self.queries += 1;
                var reader: Reader = .{ .body = whole[5..] };
                return self.simple(try reader.string(), out);
            },
            // Parse names the query; the rest of it is answered on Sync.
            'P' => {
                var reader: Reader = .{ .body = whole[5..] };
                _ = try reader.string(); // The statement's name.
                const text = try reader.string();
                self.extended = extendedOf(text);
                if (groupActionOf(text)) |action| {
                    self.extended = .group_change;
                    self.group_action = action;
                }
                if (groupReadOf(text)) |which| {
                    self.extended = .group_read;
                    self.group_read = which;
                }
            },
            'B' => {
                if (self.extended == .insert_check) self.bound_key_id = try bindFirstInt2(whole[5..]);
                switch (self.extended) {
                    .find_character, .create_user, .link_alt, .unlink, .name_main, .list_characters, .my_characters, .my_detail, .my_plan, .plan_add, .plan_remove, .inventory_who, .inventory_rows, .inventory_sums, .planets_who, .planets_lines, .industry_who, .industry_jobs, .today_needs, .dens_who, .dens_lines, .fleets_page, .fleets_ask, .fleets_commander, .shopping_lists, .shopping_make, .shopping_copy, .shopping_rename, .shopping_delete, .shopping_amount, .shopping_remove, .shopping_add_types, .shopping_add_named, .shopping_head, .shopping_things, .stockpiles_read, .stockpiles_make, .stockpiles_rename, .stockpiles_delete, .stockpiles_place, .stockpiles_alerts, .stockpiles_characters, .stockpiles_thing, .stockpiles_remove, .stockpiles_add_types, .stockpiles_add_named, .stockpiles_add_list, .stockpiles_to_list, .stockpiles_head, .stockpiles_counted, .stockpiles_things, .stockpiles_find, .contracts_who, .projects_who, .contract_rows, .project_rows, .notes_read, .alerts_choose, .alerts_seen, .choose_main, .remove_character, .set_label, .set_features, .remove_access, .read_account, .read_setup, .save_account, .read_leave, .save_leave, .append_audit, .list_leaves, .list_inactive, .list_availability, .group_change, .group_read => try self.bind(whole[5..]),
                    .store_token => try stand_in_login.bindToken(self, whole[5..]),
                    .read_contact, .set_contact, .read_pending, .confirm_contact, .remove_contact => try stand_in_contact.bindContact(self, whole[5..]),
                    .checkin_candidates, .checkin_queue => try stand_in_checkin.bindCheckin(self, whole[5..]),
                    .set_choices, .turn_off_leadership, .turn_off_alerts => try stand_in_contact.bindContact(self, whole[5..]),
                    else => {},
                }
            },
            'D', 'E', 'H' => {},
            'S' => {
                self.queries += 1;
                return switch (self.extended) {
                    .migration_read => self.read(out),
                    .role_check => self.roleCheck(out),
                    .keys_in_use, .checks, .insert_check, .sweep_batch, .due_affiliations, .due_names, .due_hooks => self.tokens(out),
                    .find_character, .create_user, .link_alt, .unlink, .name_main, .list_characters, .my_characters, .my_detail, .my_plan, .plan_add, .plan_remove, .inventory_who, .inventory_rows, .inventory_sums, .planets_who, .planets_lines, .industry_who, .industry_jobs, .today_needs, .dens_who, .dens_lines, .fleets_page, .fleets_ask, .fleets_commander, .shopping_lists, .shopping_make, .shopping_copy, .shopping_rename, .shopping_delete, .shopping_amount, .shopping_remove, .shopping_add_types, .shopping_add_named, .shopping_head, .shopping_things, .stockpiles_read, .stockpiles_make, .stockpiles_rename, .stockpiles_delete, .stockpiles_place, .stockpiles_alerts, .stockpiles_characters, .stockpiles_thing, .stockpiles_remove, .stockpiles_add_types, .stockpiles_add_named, .stockpiles_add_list, .stockpiles_to_list, .stockpiles_head, .stockpiles_counted, .stockpiles_things, .stockpiles_find, .contracts_who, .projects_who, .contract_rows, .project_rows, .notes_read, .alerts_choose, .alerts_seen, .choose_main, .remove_character, .set_label, .set_features, .remove_access, .read_account, .read_setup, .save_account, .read_leave, .save_leave, .append_audit, .list_leaves, .list_inactive, .list_availability => stand_in_login.login(self, out),
                    .store_token => stand_in_login.storeToken(self, out),
                    .group_change => stand_in_groups.groupChange(self, out),
                    .group_read => stand_in_groups.groupRead(self, out),
                    .read_contact, .set_contact, .read_pending, .confirm_contact, .remove_contact => stand_in_contact.contact(self, out),
                    .checkin_candidates, .checkin_queue => stand_in_checkin.checkin(self, out),
                    .set_choices, .turn_off_leadership, .turn_off_alerts => stand_in_contact.contact(self, out),
                    .unknown => {
                        try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
                        try out.ready();
                    },
                };
            },
            'X' => self.state = .closed,
            else => return error.Malformed,
        }
        assert(self.state == .ready or self.state == .closed);
    }

    fn simple(self: *StandIn, text: []const u8, out: *Output) Error!void {
        assert(self.state == .ready);
        if (std.mem.startsWith(u8, text, "CREATE TABLE IF NOT EXISTS schema_migrations")) {
            // The table, the hash column's check and the hashes' backfill, as Postgres tags them.
            try out.message('C', "CREATE TABLE\x00");
            try out.message('C', "DO\x00");
            try out.message('C', "UPDATE 0\x00");
        } else if (std.mem.find(u8, text, "INSERT INTO schema_migrations") != null) {
            self.schema.* += 1;
            try out.message('C', "INSERT 0 1\x00");
        } else if (std.mem.startsWith(u8, text, "DO $grant$ BEGIN IF current_user = ") and
            std.mem.eql(u8, self.options.user, "coalition_app"))
        {
            // The grants' first statement raises when the app's own role runs them.
            try out.message('E', "SERROR\x00CP0001\x00Mmigrate signs in as the owner, never as coalition_app\x00\x00");
        } else if (std.mem.startsWith(u8, text, "DO $grant$ BEGIN IF current_user = ") and self.options.refuse_grants) {
            try out.message('E', "SERROR\x00C42501\x00Mpermission denied\x00\x00");
        } else if (std.mem.startsWith(u8, text, "DO $grant$ BEGIN IF current_user = ")) {
            // The grants, which change no version.
            for (grant_tags) |tag| {
                try out.begin('C');
                try out.bytes(tag);
                try out.bytes("\x00");
                out.finish();
            }
        } else if (std.mem.eql(u8, text, "SELECT 1")) {
            try out.message('T', "\x00\x01?column?\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x17\x00\x04\xff\xff\xff\xff\x00\x00");
            try out.message('D', "\x00\x01\x00\x00\x00\x011");
            try out.message('C', "SELECT 1\x00");
        } else {
            try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
        }
        try out.ready();
        assert(out.length >= 6);
    }

    /// The migrator's read: the highest version and the count, both the schema's version,
    /// and the changed step the options name, if any.
    fn read(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        const version = self.schema.*;
        try out.message('1', "");
        try out.message('2', "");
        try out.message('T', "\x00\x03max\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x17\x00\x04\xff\xff\xff\xff\x00\x01" ++
            "count\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01" ++
            "min\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x17\x00\x04\xff\xff\xff\xff\x00\x01");
        try out.begin('D');
        try out.int(i16, 3);
        try out.int(i32, 4);
        try out.int(i32, @intCast(version));
        try out.int(i32, 8);
        try out.int(i64, version);
        if (self.options.changed) |changed| {
            try out.int(i32, 4);
            try out.int(i32, @intCast(changed));
        } else {
            try out.int(i32, -1);
        }
        out.finish();
        try out.message('C', "SELECT 1\x00");
        try out.ready();
        assert(self.schema.* == version);
    }

    /// The server's role check: the schema's version and what the options say the role may
    /// do to the audit log. With no version yet the stand-in has no `schema_migrations`
    /// table, so it answers as Postgres does, with 42P01.
    fn roleCheck(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        assert(self.extended == .role_check);
        const version = self.schema.*;
        defer if (self.options.catch_up) |to| {
            if (to > version) self.schema.* = to;
        };
        if (version == 0) {
            try out.message('E', "SERROR\x00C42P01\x00Mrelation \"schema_migrations\" does not exist\x00\x00");
            return out.ready();
        }
        try out.message('1', "");
        try out.message('2', "");
        try out.message('T', "\x00\x03coalesce\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x17\x00\x04\xff\xff\xff\xff\x00\x01" ++
            "coalesce\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x10\x00\x01\xff\xff\xff\xff\x00\x01" ++
            "coalesce\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x10\x00\x01\xff\xff\xff\xff\x00\x01");
        try out.begin('D');
        try out.int(i16, 3);
        try out.int(i32, 4);
        try out.int(i32, @intCast(version));
        try out.int(i32, 1);
        try out.int(u8, @intFromBool(self.options.audit == .owned));
        try out.int(i32, 1);
        // An owner may always change its own table's rows, as has_table_privilege says.
        try out.int(u8, @intFromBool(self.options.audit != .kept_apart));
        out.finish();
        try out.message('C', "SELECT 1\x00");
        try out.ready();
        assert(self.schema.* == version);
    }

    /// The token check's and the sweeps' queries: the reads find nothing, and an insert
    /// returns the key ID it bound.
    fn tokens(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        assert(self.extended != .migration_read and self.extended != .unknown);
        const column = "\x00\x00\x00\x00\x00\x00\x00";
        const int2 = "\x00\x00\x00\x15\x00\x02\xff\xff\xff\xff\x00\x01";
        const int8 = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
        const bytea = "\x00\x00\x00\x11\xff\xff\xff\xff\xff\xff\x00\x01";
        const sealed = "version" ++ column ++ int2 ++ "key_id" ++ column ++ int2 ++
            "nonce" ++ column ++ bytea ++ "tag" ++ column ++ bytea ++ "ciphertext" ++ column ++ bytea;
        try out.message('1', "");
        try out.message('2', "");
        switch (self.extended) {
            .keys_in_use => try out.message('T', "\x00\x01key_id" ++ column ++ int2),
            .checks => try out.message('T', "\x00\x05" ++ sealed),
            .sweep_batch => try out.message('T', "\x00\x06character_id" ++ column ++ int8 ++ sealed),
            .due_affiliations => try out.message('T', "\x00\x01character_id" ++ column ++ int8),
            .due_names => try out.message('T', "\x00\x01id" ++ column ++ int8),
            .due_hooks => {
                const text = "\x00\x00\x00\x19\xff\xff\xff\xff\xff\xff\x00\x01";
                try out.message('T', "\x00\x0cs" ++ column ++ int2 ++ "u" ++ column ++ int8 ++ "z" ++ column ++ text ++
                    "m" ++ column ++ int8 ++ "c" ++ column ++ int8 ++ "n" ++ column ++ int8 ++ "t" ++ column ++ int2 ++ sealed);
            },
            .insert_check => {
                try out.message('T', "\x00\x01key_id" ++ column ++ int2);
                try out.begin('D');
                try out.int(i16, 1);
                try out.int(i32, 2);
                try out.int(i16, self.bound_key_id);
                out.finish();
            },
            else => unreachable, // `query` sends only the token statements here.
        }
        try out.message('C', if (self.extended == .insert_check) "INSERT 0 1\x00" else "SELECT 0\x00");
        try out.ready();
        self.extended = .unknown;
    }

    /// Keeps a login statement's Bind values, for its Sync.
    fn bind(self: *StandIn, body: []const u8) Error!void {
        assert(self.extended != .unknown);
        var values: [bound_max]?[]const u8 = @splat(null);
        const count = try bindValues(body, &values);
        self.bound_len = @splat(null);
        for (values[0..count], 0..) |value, at| {
            const bytes = value orelse continue;
            if (bytes.len > bound_size_max) return error.Malformed;
            @memcpy(self.bound[at][0..bytes.len], bytes);
            self.bound_len[at] = @intCast(bytes.len);
        }
        assert(count == bound_max or self.bound_len[count] == null);
    }

    /// Bound value `at`, which must be there.
    pub fn boundText(self: *const StandIn, at: u32) Error![]const u8 {
        assert(at < bound_max);
        const len = self.bound_len[at] orelse return error.Malformed;
        return self.bound[at][0..len];
    }

    /// Bound value `at` as an int8 above zero.
    pub fn boundId(self: *const StandIn, at: u32) Error!i64 {
        assert(at < bound_max);
        const bytes = try self.boundText(at);
        if (bytes.len != 8) return error.Malformed;
        const value = std.mem.readInt(i64, bytes[0..8], .big);
        if (value <= 0) return error.Malformed;
        assert(self.bound_len[at].? == 8);
        return value;
    }

    /// Bound value `at` as a bool: one byte, 0 or 1.
    pub fn boundBool(self: *const StandIn, at: u32) Error!bool {
        assert(at < bound_max);
        const bytes = try self.boundText(at);
        if (bytes.len != 1 or bytes[0] > 1) return error.Malformed;
        assert(self.bound_len[at].? == 1);
        return bytes[0] == 1;
    }

    pub fn syntaxError(self: *StandIn, out: *Output) Error!void {
        assert(self.state == .ready);
        assert(self.extended == .unknown);
        try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
        try out.ready();
    }

    fn fatal(self: *StandIn, out: *Output, code: *const [5]u8, text: []const u8) Error!void {
        assert(self.state != .closed);
        assert(text.len > 0);
        try out.begin('E');
        try out.string("SFATAL");
        try out.bytes("C");
        try out.string(code);
        try out.bytes("M");
        try out.string(text);
        try out.bytes(&.{0});
        out.finish();
        self.state = .closed;
    }
};

/// A row of one int8.
pub fn idRow(out: *Output, id: i64) Error!void {
    assert(id > 0);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, 8);
    try out.int(i64, id);
    out.finish();
}

/// The size of the whole message at the front of `input`, or null while part of it is
/// still to come. A startup message has no type byte.
fn messageSize(input: []const u8, startup: bool) Error!?u32 {
    const header: u32 = if (startup) 4 else 5;
    assert(header == 4 or header == 5);
    if (input.len < header) return null;
    const length = std.mem.readInt(i32, input[header - 4 ..][0..4], .big);
    if (length < 4 or length > message_size_max) return error.Malformed;
    const size: u32 = @as(u32, @intCast(length)) + header - 4;
    if (input.len < size) return null;
    assert(size >= 4);
    return size;
}

const Reader = struct {
    body: []const u8,
    position: u32 = 0,

    fn string(self: *Reader) Error![]const u8 {
        assert(self.position <= self.body.len);
        const end = std.mem.findScalarPos(u8, self.body, self.position, 0) orelse return error.Malformed;
        const value = self.body[self.position..end];
        self.position = @intCast(end + 1);
        assert(self.position <= self.body.len);
        return value;
    }

    fn int32(self: *Reader) Error!u32 {
        const bytes = try self.take(4);
        const value = std.mem.readInt(i32, bytes[0..4], .big);
        if (value < 0) return error.Malformed;
        assert(self.position <= self.body.len);
        return @intCast(value);
    }

    fn take(self: *Reader, count: u32) Error![]const u8 {
        assert(self.position <= self.body.len);
        if (self.body.len - self.position < count) return error.Malformed;
        const value = self.body[self.position..][0..count];
        self.position += count;
        assert(self.position <= self.body.len);
        return value;
    }
};

// ---- The child process -------------------------------------------------------------------

/// The child's connections at once. Reason: the server's pool opens at most 16.
pub const process_connections_max: u32 = 24;
/// Bytes one connection holds unanswered, and writes in one answer. Reason: the largest
/// message taken; answers are a few hundred bytes.
const process_input_max: u32 = message_size_max;
const process_output_max: u32 = 16 * 1024;
/// Polls the child makes before it gives up on its parent. Reason: one each 100 ms is
/// more than a day.
const process_polls_max: u32 = 1_000_000;
const process_poll_ms: i32 = 100;
/// The status of a child that failed rather than stopping when told.
const process_failed: u8 = 255;

/// A stand-in Postgres in a child process: its pid, its port on 127.0.0.1, and the pipe
/// whose closing tells it to exit.
pub const Process = struct {
    pid: linux.pid_t,
    port: u16,
    quit: linux.fd_t,

    /// Listens on a free port of 127.0.0.1 and forks the child that answers there, its
    /// schema starting at `schema`.
    pub fn start(options: Options, schema: u32) error{SetupFailed}!Process {
        assert(options.password.len > 0);
        assert(schema < process_failed);
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return error.SetupFailed;
        const listener: linux.fd_t = @intCast(rc);
        defer _ = linux.close(listener);
        var address: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        var size: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.bind(listener, @ptrCast(&address), size)) != .SUCCESS) return error.SetupFailed;
        if (linux.errno(linux.listen(listener, 64)) != .SUCCESS) return error.SetupFailed;
        if (linux.errno(linux.getsockname(listener, @ptrCast(&address), &size)) != .SUCCESS) return error.SetupFailed;
        var quit: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&quit, .{ .CLOEXEC = true })) != .SUCCESS) return error.SetupFailed;
        const pid_rc = linux.fork();
        if (linux.errno(pid_rc) != .SUCCESS) {
            _ = linux.close(quit[0]);
            _ = linux.close(quit[1]);
            return error.SetupFailed;
        }
        if (pid_rc == 0) {
            _ = linux.close(quit[1]);
            serveProcess(listener, quit[0], options, schema);
        }
        _ = linux.close(quit[0]);
        const process: Process = .{ .pid = @intCast(pid_rc), .port = std.mem.bigToNative(u16, address.port), .quit = quit[1] };
        assert(process.pid > 0 and process.port > 0);
        return process;
    }

    /// Tells the child to exit, waits for it, and returns its schema's version; null when
    /// it failed instead. Every other holder of the pipe's write end (a forked server not
    /// yet gone) must have exited first, or the child never sees the pipe close.
    pub fn stop(self: Process) ?u32 {
        assert(self.pid > 0);
        assert(self.quit >= 0);
        _ = linux.close(self.quit);
        var raw: i32 = 0;
        var calls: u32 = 0;
        while (calls < 64) : (calls += 1) {
            const rc = linux.waitpid(self.pid, &raw, 0);
            if (linux.errno(rc) == .INTR) continue;
            if (linux.errno(rc) != .SUCCESS) return null;
            const word: u32 = @bitCast(raw);
            if (!linux.W.IFEXITED(word)) return null;
            const status = linux.W.EXITSTATUS(word);
            return if (status == process_failed) null else status;
        }
        return null;
    }
};

/// One connection to the child: its socket, its stand-in, and bytes not yet whole
/// messages.
const ProcessConn = struct {
    fd: linux.fd_t = -1,
    server: StandIn = undefined,
    input: [process_input_max]u8 = undefined,
    input_len: u32 = 0,
};

/// The child's loop: accepts connections and answers each until the quit pipe closes,
/// then exits with its schema's version.
fn serveProcess(listener: linux.fd_t, quit: linux.fd_t, options: Options, schema_start: u32) noreturn {
    assert(listener >= 0 and quit >= 0);
    const static = struct {
        var conns: [process_connections_max]ProcessConn = @splat(.{});
        var schema: u32 = 0;
        var users: Users = .{};
        var salted: [key_size]u8 = undefined;
    };
    static.schema = schema_start;
    // Worked out once: the child answers every connection's login in turn, and a pool that
    // opens all its connections at startup would otherwise wait for one PBKDF2 each.
    saltedPassword(&options, &static.salted);
    var served = options;
    served.salted = &static.salted;
    var polls: u32 = 0;
    while (polls < process_polls_max) : (polls += 1) {
        var fds: [2 + process_connections_max]linux.pollfd = undefined;
        fds[0] = .{ .fd = quit, .events = linux.POLL.IN, .revents = 0 };
        fds[1] = .{ .fd = listener, .events = linux.POLL.IN, .revents = 0 };
        for (&static.conns, fds[2..]) |*conn, *fd| fd.* = .{ .fd = conn.fd, .events = linux.POLL.IN, .revents = 0 };
        const polled = linux.poll(&fds, fds.len, process_poll_ms);
        if (linux.errno(polled) == .INTR) continue;
        if (linux.errno(polled) != .SUCCESS) linux.exit_group(process_failed);
        if (fds[0].revents != 0) linux.exit_group(@intCast(@min(static.schema, process_failed - 1)));
        if (fds[1].revents != 0) acceptProcess(listener, &static.conns, served, &static.schema, &static.users);
        for (&static.conns, fds[2..]) |*conn, fd| {
            if (conn.fd >= 0 and fd.revents != 0) serveConn(conn);
        }
    }
    linux.exit_group(process_failed);
}

fn acceptProcess(
    listener: linux.fd_t,
    conns: *[process_connections_max]ProcessConn,
    options: Options,
    schema: *u32,
    users: *Users,
) void {
    assert(listener >= 0);
    assert(options.password.len > 0);
    const rc = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: linux.fd_t = @intCast(rc);
    for (conns) |*conn| {
        if (conn.fd >= 0) continue;
        conn.* = .{ .fd = fd };
        conn.server = .init(options, schema);
        conn.server.users = users;
        return;
    }
    _ = linux.close(fd); // Full: refused, as Postgres past max_connections.
}

/// Reads what the connection sent, answers every whole message, and closes it at end of
/// stream, on an error, or once the stand-in has closed it.
fn serveConn(conn: *ProcessConn) void {
    assert(conn.fd >= 0);
    assert(conn.input_len < conn.input.len);
    const rc = linux.read(conn.fd, conn.input[conn.input_len..].ptr, conn.input.len - conn.input_len);
    if (linux.errno(rc) == .INTR) return;
    if (linux.errno(rc) != .SUCCESS or rc == 0) return closeConn(conn);
    conn.input_len += @intCast(rc);
    var out: [process_output_max]u8 = undefined;
    var output: Output = .{ .buffer = &out };
    const taken = conn.server.feed(conn.input[0..conn.input_len], &output) catch return closeConn(conn);
    if (!writeWhole(conn.fd, out[0..output.length])) return closeConn(conn);
    @memmove(conn.input[0 .. conn.input_len - taken], conn.input[taken..conn.input_len]);
    conn.input_len -= taken;
    if (conn.server.state == .closed or conn.input_len == conn.input.len) closeConn(conn);
}

fn writeWhole(fd: linux.fd_t, bytes: []const u8) bool {
    assert(fd >= 0);
    var written: u32 = 0;
    var calls: u32 = 0;
    while (written < bytes.len and calls < 64) : (calls += 1) {
        const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        switch (linux.errno(rc)) {
            .SUCCESS => written += @intCast(rc),
            .INTR => {},
            else => return false,
        }
    }
    assert(written <= bytes.len);
    return written == bytes.len;
}

fn closeConn(conn: *ProcessConn) void {
    assert(conn.fd >= 0);
    _ = linux.close(conn.fd);
    conn.* = .{};
    assert(conn.fd == -1);
}

test "stand-in: a salted password worked out once signs exactly as one worked out per login" {
    var schema: u32 = 0;
    const options: Options = .{ .user = "app", .database = "coalition", .password = "madeUpPostgresPassword0123456789" };
    var salted: [key_size]u8 = undefined;
    saltedPassword(&options, &salted);
    var shared = options;
    shared.salted = &salted;
    const each: StandIn = .init(options, &schema);
    const once: StandIn = .init(shared, &schema);
    const message = "n=app,r=client,r=clientserver,s=c2FsdA==,i=4096,c=biws,r=clientserver";
    try std.testing.expectEqualDeep(each.signatures(message), once.signatures(message));
    // A different salted value signs differently, so the shared one is the one used.
    salted[0] ^= 1;
    try std.testing.expect(!std.mem.eql(u8, &each.signatures(message).proof, &once.signatures(message).proof));
}
