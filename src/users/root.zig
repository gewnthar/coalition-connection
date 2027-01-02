//! Users, mains and alts (roadmap core 20): a pilot is a person with a main and alts, not
//! one character.
//!
//! Job:
//!   Own the schema that ties characters to users, decide what a login does to it, and
//!   build the statements that do it. A user is a person; each character linked to them is
//!   their main or an alt. Logging in with a character no user holds makes a new user with
//!   it as main, or, when someone is already logged in, links it to that user as an alt.
//!   A character whose owner hash changed has changed EVE accounts, so it is unlinked from
//!   its old user before it is linked again. Like pg/query.zig, nothing here does I/O: the
//!   caller runs each statement through the pool and hands back the fields of its rows.
//!
//! Inputs:
//!   The character a checked token names (sso/jwt.zig); the user the request's session
//!   names, if any; and the fields of the rows `Find`, `CreateUser`, `LinkAlt` and `Unlink`
//!   return (untrusted: read back from Postgres, so parsed with named errors).
//!
//! Outputs:
//!   A `Plan`: whether to unlink the character first, then what to do. The parameters of
//!   each statement. A `Stored` row or a user ID, or a named error.
//!
//! The schema, migration 1: `users` numbers people from 1 and names each one's main;
//! `characters` holds every linked character with its user, owner hash and name. A user's
//! main must be one of their own characters (a two-column foreign key). `Unlink` of a main
//! names the user's remaining character that comes first by name their main, in the same
//! statement, so a user with characters always has one; a user left with none has no
//! main, and the next character linked to them becomes it. A user left with no characters
//! stays, so a later slice can keep their history. Each statement is one implicit transaction: `CreateUser`
//! makes the user and links its main together, `LinkAlt` links and names a missing main
//! together, and `Unlink` deletes only while the row holds the user and owner hash `Find`
//! read, so a login that raced it and linked the character again is never undone.
//!
//! Migration 5 gives each character an optional label (label.zig), the name its user
//! gives the EVE account it is on; it lives on the character's row, so unlinking the
//! character drops it, and a character linked again starts with none.
//!
//! Migration 6 gives each user a timezone and an availability (account.zig), NULL until
//! the pilot sets them. Migration 7 gives each user a leave of absence (leave.zig), NULL
//! until the pilot sets one.
//!
//! Migration 3 caps a user's characters at `characters_per_user_max`: a trigger refuses
//! the insert past it with the app's own SQLSTATE (`characters_full_sqlstate`), so
//! `LinkAlt` to a full user changes nothing and the caller refuses the login.
//!
//! Races end in a refusal the caller sees, never in a wrong link: two logins that link the
//! same character both try the insert and the primary key refuses the second (SQLSTATE
//! 23505); `Unlink` returns no row when the row changed since `Find`; and `LinkAlt` to a
//! user deleted since the session began breaks the foreign key (SQLSTATE 23503). The
//! caller may run the login again from `Find`, a bounded number of times, or refuse it.
//!
//! Limits (src/constants.zig):
//!   sso_character_name_size_max, sso_owner_hash_size_max, characters_per_user_max,
//!   character_label_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const jwt = @import("../sso/jwt.zig");

/// The job that runs `plan` for a login.
pub const link = @import("link.zig");
/// The job that reads a user's characters for their page.
pub const list = @import("list.zig");
/// The job that makes one of a user's characters their main, removes it, or labels it.
pub const choose = @import("choose.zig");
/// What an account label may hold.
pub const label = @import("label.zig");
/// The pilot's timezone and availability: their stored form and the job that reads or
/// saves them.
pub const account = @import("account.zig");
pub const my_characters = @import("my_characters.zig");
/// What the inventory page shows: the job that reads a page of a person's stored rows.
pub const inventory = @import("inventory.zig");
/// What the inventory's rows are worth, summed by character and by place.
pub const inventory_value = @import("inventory_value.zig");
/// What the planets page shows: the job that reads a person's colonies.
pub const planets = @import("planets.zig");
/// What the mercenary dens page shows: the job that reads a person's dens.
pub const dens = @import("dens.zig");
/// What the contracts and projects pages show, and who may see a corporation's lists.
pub const contracts = @import("contracts.zig");
pub const corp_sight = @import("corp_sight.zig");
/// A colony's state, judged once for the planets page and the industry overview.
pub const colony_state = @import("colony_state.zig");
/// What the industry overview shows: the job that reads a person's slots, jobs and colonies.
pub const industry = @import("industry.zig");
/// What needs the pilot now: the front page's one read across their characters.
pub const today = @import("today.zig");
pub const fats = @import("fats.zig");
pub const fats_page = @import("fats_page.zig");
pub const fats_sweep = @import("fats_sweep.zig");
pub const shopping = @import("shopping.zig");
pub const shopping_paste = @import("shopping_paste.zig");
pub const shopping_page = @import("shopping_page.zig");
pub const stockpiles = @import("stockpiles.zig");
pub const stockpiles_page = @import("stockpiles_page.zig");
/// Training plans: migration 36's table, the statements that add, remove and read a plan,
/// and the order and times worked out from it.
pub const training = @import("training.zig");
pub const notifications = @import("notifications.zig");
/// The pilot's leave of absence: its stored form and the job that reads or saves it.
pub const leave = @import("leave.zig");
/// The pilot's contact email: migration 10, its statements and the job that runs them.
pub const contact = @import("contact.zig");
/// The pilot's email choices: migration 13 and their statements.
pub const contact_choices = @import("contact_choices.zig");
/// Features, the scopes each reads with, and each person's choices (migration 15).
pub const features = @import("features.zig");
/// The setup checklist: what a pilot has set up, read in one statement.
pub const setup = @import("setup.zig");

/// A user's ID, as the users table numbers them from 1.
pub const UserId = u64;

pub const name_size_max: u32 = constants.sso_character_name_size_max;
pub const owner_hash_size_max: u32 = constants.sso_owner_hash_size_max;

comptime {
    assert(owner_hash_size_max <= std.math.maxInt(u8));
    assert(name_size_max == jwt.name_size_max and owner_hash_size_max == jwt.owner_hash_size_max);
}

/// Migration 1: users, and the characters linked to them.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE users (
    \\    id int8 GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    \\    main_character_id int8,
    \\    created_at timestamptz NOT NULL DEFAULT now()
    \\);
    \\CREATE TABLE characters (
    \\    character_id int8 PRIMARY KEY CHECK (character_id > 0),
    \\    user_id int8 NOT NULL REFERENCES users (id),
    \\    owner_hash text NOT NULL CHECK (octet_length(owner_hash) BETWEEN 1 AND {d}),
    \\    name text NOT NULL CHECK (octet_length(name) BETWEEN 1 AND {d}),
    \\    linked_at timestamptz NOT NULL DEFAULT now(),
    \\    UNIQUE (user_id, character_id)
    \\);
    \\ALTER TABLE users ADD CONSTRAINT users_main_is_own FOREIGN KEY (id, main_character_id)
    \\    REFERENCES characters (user_id, character_id) ON DELETE SET NULL (main_character_id)
, .{ owner_hash_size_max, name_size_max });

/// The SQLSTATE `characters_cap_sql`'s trigger raises when a user already has
/// `characters_per_user_max` characters. A code of the app's own, in a class Postgres
/// leaves to applications (first character 5 to 9 or I to Z, and not one Postgres uses),
/// so no other refusal is read as a full user.
pub const characters_full_sqlstate = "UC001";
/// The SQLSTATE the trigger raises when it runs outside READ COMMITTED, where its count
/// could miss a racing insert: the insert is refused rather than let past the cap.
pub const characters_isolation_sqlstate = "UC002";

/// Migration 3: no insert gives a user more than `characters_per_user_max` characters,
/// whichever statement makes it (no statement moves a character between users). The
/// trigger locks the user's row before it counts, and under READ COMMITTED, Postgres's
/// default and the app's, each statement in a PL/pgSQL body reads a fresh snapshot, so
/// two logins linking to one user at once count one after the other and the cap holds
/// under a race too. At any other isolation level the trigger refuses the insert. It runs
/// before the insert's unique and foreign key checks.
pub const characters_cap_sql = std.fmt.comptimePrint(
    \\CREATE FUNCTION characters_per_user_check() RETURNS trigger LANGUAGE plpgsql AS $check$
    \\BEGIN
    \\    IF current_setting('transaction_isolation') <> 'read committed' THEN
    \\        RAISE EXCEPTION 'the characters cap needs read committed' USING ERRCODE = '{s}';
    \\    END IF;
    \\    PERFORM 1 FROM users WHERE id = NEW.user_id FOR NO KEY UPDATE;
    \\    IF (SELECT count(*) FROM characters WHERE user_id = NEW.user_id) >= {d} THEN
    \\        RAISE EXCEPTION 'user % has {d} characters already', NEW.user_id USING ERRCODE = '{s}';
    \\    END IF;
    \\    RETURN NEW;
    \\END
    \\$check$;
    \\CREATE TRIGGER characters_per_user BEFORE INSERT ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION characters_per_user_check()
, .{ characters_isolation_sqlstate, characters_per_user_max, characters_per_user_max, characters_full_sqlstate });

/// Migration 5: each character's optional account label. The check repeats the app's byte
/// limit and trimming (label.zig), so no statement stores a label the app would refuse to
/// read back; NULL is no label.
pub const label_sql = std.fmt.comptimePrint(
    \\ALTER TABLE characters ADD COLUMN label text
    \\    CHECK (label IS NULL OR (octet_length(label) BETWEEN 1 AND {d} AND label = btrim(label, ' ')))
, .{label.size_max});

/// The user a character is linked to, and the owner hash it was linked with.
pub const Find = query.Statement(
    "SELECT user_id, owner_hash FROM characters WHERE character_id = $1",
    &.{.int8},
    &.{ .int8, .text },
);

/// A new user with the character as main, in one statement. Returns the user's ID.
pub const CreateUser = query.Statement(
    "WITH created AS (INSERT INTO users (main_character_id) VALUES ($1) RETURNING id) " ++
        "INSERT INTO characters (character_id, user_id, owner_hash, name) " ++
        "SELECT $1, id, $2, $3 FROM created RETURNING user_id",
    &.{ .int8, .text, .text },
    &.{.int8},
);

/// The character as an alt of a user, and as their main when they have none. Returns the
/// user's ID.
pub const LinkAlt = query.Statement(
    "WITH linked AS (INSERT INTO characters (character_id, user_id, owner_hash, name) " ++
        "VALUES ($1, $2, $3, $4) RETURNING user_id), " ++
        "named AS (UPDATE users SET main_character_id = $1 WHERE id = $2 AND main_character_id IS NULL) " ++
        "SELECT user_id FROM linked",
    &.{ .int8, .int8, .text, .text },
    &.{.int8},
);

/// Unlinks the character while its row still holds the user and owner hash `Find` read.
/// Returns the old user's ID, or no row when a racing login got there first. When it was
/// the old user's main, their remaining character first by name (byte for byte, then by
/// ID) becomes the main in the same statement; the subquery
/// still sees the deleted row, so it leaves it out. The foreign key's ON DELETE SET NULL
/// runs at the statement's end and finds the main already moved; with no character left,
/// the main is NULL. One race still leaves a NULL main beside characters: a `LinkAlt` to
/// the same user that commits while this statement waits on the user's row, whose new
/// character this statement's snapshot can't see. The user's next login names a main
/// again (`NameMain`), and until then the characters page lists no main and removes
/// nothing. A promotion that picks a character a racing `RemoveCharacter` just deleted is
/// refused by the foreign key (23503), and the login that ran it may retry.
pub const Unlink = query.Statement(
    "WITH gone AS (DELETE FROM characters WHERE character_id = $1 AND owner_hash = $2 AND user_id = $3 " ++
        "RETURNING user_id, character_id), " ++
        "promoted AS (UPDATE users u SET main_character_id = (SELECT c.character_id FROM characters c " ++
        "WHERE c.user_id = g.user_id AND c.character_id <> g.character_id " ++
        "ORDER BY c.name COLLATE \"C\", c.character_id LIMIT 1) " ++
        "FROM gone g WHERE u.id = g.user_id AND u.main_character_id = g.character_id) " ++
        "SELECT user_id FROM gone",
    &.{ .int8, .text, .int8 },
    &.{.int8},
);

/// The login's own statement, run at every login: names `$2` the main of user `$1` when
/// they have none, notes the login's time in `last_login_at`, then returns their main's
/// name: the one just named, or else the one they had. No row means the user or their
/// main is gone.
pub const NameMain = query.Statement(
    "WITH named AS (UPDATE users SET main_character_id = coalesce(main_character_id, $2), last_login_at = now() " ++
        "WHERE id = $1 RETURNING main_character_id) " ++
        "SELECT name FROM characters WHERE user_id = $1 AND character_id = (SELECT main_character_id FROM named)",
    &.{ .int8, .int8 },
    &.{.text},
);

/// Makes character `$2` the main of user `$1`, when it is one of theirs, and returns its
/// name. No row means it isn't theirs (or no longer is, or the user is gone): nothing
/// changed. The join is on the user's own characters; only a login that moves the
/// character to another user, or a `RemoveCharacter` of it, between the join and the
/// update makes the two-column foreign key refuse it (23503), which the caller answers as
/// a retry.
pub const ChooseMain = query.Statement(
    "UPDATE users u SET main_character_id = c.character_id FROM characters c " ++
        "WHERE u.id = $1 AND c.user_id = $1 AND c.character_id = $2 RETURNING c.name",
    &.{ .int8, .int8 },
    &.{.text},
);

/// Removes character `$2` from user `$1`, when it is one of theirs and not their main,
/// and returns its name; its stored tokens go with it (the foreign key's ON DELETE
/// CASCADE). No row means it isn't theirs, is their main, or the user has no main: nothing
/// changed. A user with a main always keeps it, so the last character is never removed.
/// The user's row is locked first, so the check reads the main as it stands once any
/// racing `ChooseMain` or `Unlink` that changed it has committed. A `ChooseMain` of the
/// same character that waited on that lock still sets the main to the deleted character,
/// which the foreign key refuses (23503): that choice answers 503, and nothing changes.
pub const RemoveCharacter = query.Statement(
    "WITH owner AS (SELECT main_character_id FROM users WHERE id = $1 FOR NO KEY UPDATE) " ++
        "DELETE FROM characters c USING owner o WHERE c.user_id = $1 AND c.character_id = $2 " ++
        "AND c.character_id <> o.main_character_id RETURNING c.name",
    &.{ .int8, .int8 },
    &.{.text},
);

/// Sets the label of character `$2` to `$3` (NULL clears it), when it is one of user
/// `$1`'s, and returns its name. No row means it isn't theirs (or the user is gone):
/// nothing changed. The label has been checked (label.zig); the column's check repeats
/// its byte limit and trimming.
pub const SetLabel = query.Statement(
    "UPDATE characters SET label = $3 WHERE user_id = $1 AND character_id = $2 RETURNING name",
    &.{ .int8, .int8, .text },
    &.{.text},
);

comptime {
    // The job runs either statement with the same parameters and reads the same row.
    assert(ChooseMain.Parameters == RemoveCharacter.Parameters);
}

/// Characters one user may have, and so the rows `ListCharacters` may return.
pub const characters_per_user_max: u32 = constants.characters_per_user_max;

/// Every character of user `$1`: its ID, its name, whether it is their main, its
/// label, the scopes its stored token holds (0 with none), and the user's chosen features
/// as a set (src/users/features.zig), the same on every row. The main comes first, then
/// the rest grouped by label, the labelled ones by label and those with none last, each group by name, byte for byte (the "C" collation,
/// so the order doesn't hang on the database's locale), then by ID. It asks for one row
/// past the per-user limit, so a user over it is told apart from one at it.
pub const ListCharacters = query.Statement(std.fmt.comptimePrint(
    "SELECT c.character_id, c.name, coalesce(c.character_id = u.main_character_id, false), c.label, " ++
        "coalesce(t.scopes, 0), (SELECT coalesce(bit_or(1::int8 << f.feature), 0) FROM user_features f WHERE f.user_id = $1) " ++
        "FROM characters c JOIN users u ON u.id = c.user_id LEFT JOIN esi_tokens t ON t.character_id = c.character_id " ++
        "WHERE c.user_id = $1 " ++
        "ORDER BY 3 DESC, c.label IS NULL, c.label COLLATE \"C\", c.name COLLATE \"C\", c.character_id LIMIT {d}",
    .{characters_per_user_max + 1},
), &.{.int8}, &.{ .int8, .text, .bool, .text, .int8, .int8 });

pub const Error = error{
    /// A character ID above int8's range, which the table can't hold; or one read back
    /// that is null, not an int8, or not above zero.
    CharacterIdInvalid,
    /// A user ID read back or given that is null, not an int8, or not above zero.
    UserIdInvalid,
    /// An owner hash read back that is null, empty, too long, or holds a byte outside
    /// printable ASCII or a space.
    OwnerHashInvalid,
    /// A name read back that is null, empty, too long, or not a name EVE allows.
    NameInvalid,
    /// A token's scopes read back that are null, not an int8, or below zero.
    ScopesInvalid,
    /// A feature set read back that is null, not an int8, or names a feature the table
    /// doesn't.
    FeaturesInvalid,
    /// A main flag read back that is null or not a binary bool.
    MainFlagInvalid,
    /// A label read back that the app would not store (label.zig).
    LabelInvalid,
};

/// One row of `ListCharacters`.
pub const Listed = struct {
    id: u64,
    name: [name_size_max]u8,
    name_len: u8,
    main: bool,
    /// The character's label; empty when it has none.
    label: label.Label,
    /// The known scopes its stored token holds; 0 with no token. Read by the characters
    /// page's list (list.zig) only.
    scopes: u64 = 0,

    pub fn nameSlice(listed: *const Listed) []const u8 {
        assert(listed.name_len > 0 and listed.name_len <= name_size_max);
        assert(listed.id > 0);
        return listed.name[0..listed.name_len];
    }
};

/// A character's row, as `Find` read it.
pub const Stored = struct {
    user: UserId,
    owner_hash: [owner_hash_size_max]u8,
    owner_hash_len: u8,

    pub fn ownerHashSlice(stored: *const Stored) []const u8 {
        assert(stored.owner_hash_len > 0);
        assert(stored.owner_hash_len <= owner_hash_size_max);
        return stored.owner_hash[0..stored.owner_hash_len];
    }
};

pub const Action = union(enum) {
    /// The character is already this user's: log in as them, change nothing.
    existing: UserId,
    /// Nobody is logged in and no user holds the character: `CreateUser`.
    create_user,
    /// The character becomes an alt of the logged-in user: `LinkAlt`.
    link_alt: UserId,
    /// Another user holds the character, under the same owner: change nothing and refuse
    /// the login; the session that was there stays as it was.
    linked_elsewhere,
};

pub const Plan = struct {
    /// The character changed EVE accounts: `Unlink` it from its old user first.
    unlink: bool,
    action: Action,
};

/// What a login with `character` does, given its row (null when no user holds it) and the
/// user the request's session names (null when nobody is logged in).
pub fn plan(character: *const jwt.Character, stored: ?*const Stored, session_user: ?UserId) Plan {
    assert(character.id > 0);
    assert(session_user == null or session_user.? > 0);
    const unlink = if (stored) |row|
        !std.mem.eql(u8, row.ownerHashSlice(), character.ownerHashSlice())
    else
        false;
    const result: Plan = if (stored != null and !unlink) .{
        .unlink = false,
        .action = if (session_user == null or session_user.? == stored.?.user)
            .{ .existing = stored.?.user }
        else
            .linked_elsewhere,
    } else .{
        .unlink = unlink,
        .action = if (session_user) |user| .{ .link_alt = user } else .create_user,
    };
    assert(!result.unlink or stored != null);
    assert(result.action != .existing or (stored != null and !result.unlink));
    return result;
}

/// The character's ID as int8, or an error when it is above int8's range.
pub fn characterId(id: u64) Error!i64 {
    assert(id > 0);
    if (id > std.math.maxInt(i64)) return error.CharacterIdInvalid;
    const result: i64 = @intCast(id);
    assert(@as(u64, @intCast(result)) == id);
    return result;
}

fn userIdValue(user: UserId) Error!i64 {
    if (user == 0 or user > std.math.maxInt(i64)) return error.UserIdInvalid;
    assert(user > 0);
    const result: i64 = @intCast(user);
    assert(@as(UserId, @intCast(result)) == user);
    return result;
}

pub fn findParameters(character: *const jwt.Character) Error!Find.Parameters {
    assert(character.id > 0);
    const id = try characterId(character.id);
    const parameters: Find.Parameters = .{.{ .int8 = id }};
    assert(@as(u64, @intCast(parameters[0].?.int8)) == character.id);
    return parameters;
}

/// `CreateUser`'s parameters; they point into `character`.
pub fn createParameters(character: *const jwt.Character) Error!CreateUser.Parameters {
    assertCharacter(character);
    const id = try characterId(character.id);
    const parameters: CreateUser.Parameters = .{
        .{ .int8 = id },
        .{ .text = character.ownerHashSlice() },
        .{ .text = character.nameSlice() },
    };
    assert(@as(u64, @intCast(parameters[0].?.int8)) == character.id);
    return parameters;
}

/// `LinkAlt`'s parameters; they point into `character`.
pub fn linkParameters(character: *const jwt.Character, user: UserId) Error!LinkAlt.Parameters {
    assertCharacter(character);
    const id = try characterId(character.id);
    const parameters: LinkAlt.Parameters = .{
        .{ .int8 = id },
        .{ .int8 = try userIdValue(user) },
        .{ .text = character.ownerHashSlice() },
        .{ .text = character.nameSlice() },
    };
    assert(@as(u64, @intCast(parameters[0].?.int8)) == character.id);
    return parameters;
}

/// `Unlink`'s parameters: the character, and the owner hash and user its row holds. They
/// point into `stored`.
pub fn unlinkParameters(character: *const jwt.Character, stored: *const Stored) Error!Unlink.Parameters {
    assert(character.id > 0);
    assert(stored.user > 0);
    const id = try characterId(character.id);
    const parameters: Unlink.Parameters = .{
        .{ .int8 = id },
        .{ .text = stored.ownerHashSlice() },
        .{ .int8 = try userIdValue(stored.user) },
    };
    assert(@as(u64, @intCast(parameters[2].?.int8)) == stored.user);
    return parameters;
}

/// `NameMain`'s parameters: the user, and the character that logged in, which becomes
/// their main if they have none.
pub fn nameMainParameters(user: UserId, character: *const jwt.Character) Error!NameMain.Parameters {
    assert(character.id > 0);
    assert(user > 0);
    const parameters: NameMain.Parameters = .{
        .{ .int8 = try userIdValue(user) },
        .{ .int8 = try characterId(character.id) },
    };
    assert(@as(u64, @intCast(parameters[1].?.int8)) == character.id);
    return parameters;
}

/// `ChooseMain`'s parameters: the user, and the character they chose as main.
pub fn chooseParameters(user: UserId, character: u64) Error!ChooseMain.Parameters {
    assert(user > 0);
    assert(character > 0);
    const parameters: ChooseMain.Parameters = .{
        .{ .int8 = try userIdValue(user) },
        .{ .int8 = try characterId(character) },
    };
    assert(@as(u64, @intCast(parameters[1].?.int8)) == character);
    return parameters;
}

/// `SetLabel`'s parameters: the user, the character, and its new label (NULL when empty).
/// They point into `new_label`.
pub fn labelParameters(user: UserId, character: u64, new_label: *const label.Label) Error!SetLabel.Parameters {
    assert(user > 0);
    assert(character > 0);
    const parameters: SetLabel.Parameters = .{
        .{ .int8 = try userIdValue(user) },
        .{ .int8 = try characterId(character) },
        if (new_label.len == 0) null else .{ .text = new_label.slice() },
    };
    assert(@as(u64, @intCast(parameters[1].?.int8)) == character);
    assert((parameters[2] == null) == (new_label.len == 0));
    return parameters;
}

/// `ListCharacters`'s parameter: the user whose characters it reads.
pub fn listParameters(user: UserId) Error!ListCharacters.Parameters {
    assert(user > 0);
    const parameters: ListCharacters.Parameters = .{.{ .int8 = try userIdValue(user) }};
    assert(@as(UserId, @intCast(parameters[0].?.int8)) == user);
    return parameters;
}

/// `ListCharacters`'s row, from its four fields as `query.Row.field` gives them.
/// A token's scopes read back: bits of scopes the app doesn't know are ignored.
pub fn decodeScopes(field: ?[]const u8) Error!u64 {
    const bytes = field orelse return error.ScopesInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.ScopesInvalid;
    if (value < 0) return error.ScopesInvalid;
    const mask = @as(u64, @intCast(value)) & features.scopes.known;
    assert(mask & ~features.scopes.known == 0);
    return mask;
}

/// A user's chosen features read back, refused when they name a feature the table doesn't.
pub fn decodeFeatures(field: ?[]const u8) Error!u64 {
    const bytes = field orelse return error.FeaturesInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.FeaturesInvalid;
    const set = features.setOf(value) catch return error.FeaturesInvalid;
    assert(set & ~features.known == 0);
    return set;
}

pub fn decodeListed(
    id_field: ?[]const u8,
    name_field: ?[]const u8,
    main_field: ?[]const u8,
    label_field: ?[]const u8,
) Error!Listed {
    const id_bytes = id_field orelse return error.CharacterIdInvalid;
    const id = query.decodeInt(i64, id_bytes) catch return error.CharacterIdInvalid;
    if (id <= 0) return error.CharacterIdInvalid;
    const name = try decodeName(name_field);
    const main_bytes = main_field orelse return error.MainFlagInvalid;
    const main = query.decodeBool(main_bytes) catch return error.MainFlagInvalid;
    const stored = (try label.decodeStored(label_field)) orelse label.Label{};
    var listed: Listed = .{
        .id = @intCast(id),
        .name = undefined,
        .name_len = @intCast(name.len),
        .main = main,
        .label = stored,
    };
    @memcpy(listed.name[0..name.len], name);
    assert(@as(i64, @intCast(listed.id)) == id);
    assert(std.mem.eql(u8, listed.nameSlice(), name));
    return listed;
}

/// A character a checked token names: an ID, and a name and owner hash within limits.
fn assertCharacter(character: *const jwt.Character) void {
    assert(character.id > 0);
    assert(character.name_len > 0 and character.name_len <= name_size_max);
    assert(character.owner_hash_len > 0 and character.owner_hash_len <= owner_hash_size_max);
}

/// A user ID column in binary format: an int8 above zero.
pub fn decodeUserId(field: ?[]const u8) Error!UserId {
    const bytes = field orelse return error.UserIdInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.UserIdInvalid;
    if (value <= 0) return error.UserIdInvalid;
    const user: UserId = @intCast(value);
    assert(@as(i64, @intCast(user)) == value);
    assert(bytes.len == @sizeOf(i64));
    return user;
}

/// `Find`'s row, from its two fields as `query.Row.field` gives them.
pub fn decodeStored(user_field: ?[]const u8, owner_hash_field: ?[]const u8) Error!Stored {
    const user = try decodeUserId(user_field);
    const owner_hash = owner_hash_field orelse return error.OwnerHashInvalid;
    if (owner_hash.len == 0 or owner_hash.len > owner_hash_size_max) return error.OwnerHashInvalid;
    if (!jwt.ownerValid(owner_hash)) return error.OwnerHashInvalid;
    var stored: Stored = .{ .user = user, .owner_hash = undefined, .owner_hash_len = @intCast(owner_hash.len) };
    @memcpy(stored.owner_hash[0..owner_hash.len], owner_hash);
    assert(stored.user == user);
    assert(std.mem.eql(u8, stored.ownerHashSlice(), owner_hash));
    return stored;
}

/// A name column read back: text EVE allows, within the token's limit. Returns the bytes,
/// which point into `field`.
pub fn decodeName(field: ?[]const u8) Error![]const u8 {
    const name = field orelse return error.NameInvalid;
    if (name.len == 0 or name.len > name_size_max) return error.NameInvalid;
    if (!jwt.nameValid(name)) return error.NameInvalid;
    assert(name.len <= name_size_max);
    assert(name.ptr == field.?.ptr);
    return name;
}

// ---- Tests -------------------------------------------------------------------------------

test {
    _ = @import("install_scopes.zig");
    _ = link;
    _ = list;
    _ = my_characters;
    _ = inventory;
    _ = inventory_value;
    _ = planets;
    _ = dens;
    _ = contracts;
    _ = corp_sight;
    _ = colony_state;
    _ = industry;
    _ = today;
    _ = fats;
    _ = fats_page;
    _ = fats_sweep;
    _ = shopping;
    _ = shopping_paste;
    _ = shopping_page;
    _ = stockpiles;
    _ = stockpiles_page;
    _ = training;
    _ = notifications;
    _ = choose;
    _ = label;
    _ = account;
    _ = leave;
    _ = contact;
    _ = contact_choices;
    _ = features;
    _ = setup;
}

const testing = std.testing;
const wire = @import("../pg/wire.zig");

fn testCharacter(id: u64, owner_hash: []const u8) jwt.Character {
    assert(id > 0);
    assert(owner_hash.len > 0 and owner_hash.len <= owner_hash_size_max);
    const name = "Test Pilot";
    var character: jwt.Character = .{
        .id = id,
        .name = undefined,
        .name_len = name.len,
        .owner_hash = undefined,
        .owner_hash_len = @intCast(owner_hash.len),
    };
    @memcpy(character.name[0..name.len], name);
    @memcpy(character.owner_hash[0..owner_hash.len], owner_hash);
    return character;
}

/// `count` bytes of 'h', for tests.
fn hashes(comptime count: u32) []const u8 {
    comptime assert(count > 0 and count <= 2 * owner_hash_size_max);
    const filled = comptime fill: {
        var bytes: [count]u8 = undefined;
        @memset(&bytes, 'h');
        break :fill bytes;
    };
    assert(filled.len == count);
    return &filled;
}

fn testStored(user: UserId, owner_hash: []const u8) !Stored {
    assert(user > 0 and user <= std.math.maxInt(i64));
    assert(owner_hash.len > 0);
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, @intCast(user), .big);
    return decodeStored(&bytes, owner_hash);
}

test "plan: every pairing of the character's row and the session" {
    const character = testCharacter(90000001, "hashA");
    const same = try testStored(7, "hashA");
    const moved = try testStored(7, "hashB");
    const Case = struct { stored: ?*const Stored, session: ?UserId, want: Plan };
    const cases = [_]Case{
        .{ .stored = null, .session = null, .want = .{ .unlink = false, .action = .create_user } },
        .{ .stored = null, .session = 3, .want = .{ .unlink = false, .action = .{ .link_alt = 3 } } },
        .{ .stored = &same, .session = null, .want = .{ .unlink = false, .action = .{ .existing = 7 } } },
        .{ .stored = &same, .session = 7, .want = .{ .unlink = false, .action = .{ .existing = 7 } } },
        .{ .stored = &same, .session = 3, .want = .{ .unlink = false, .action = .linked_elsewhere } },
        .{ .stored = &moved, .session = null, .want = .{ .unlink = true, .action = .create_user } },
        .{ .stored = &moved, .session = 7, .want = .{ .unlink = true, .action = .{ .link_alt = 7 } } },
        .{ .stored = &moved, .session = 3, .want = .{ .unlink = true, .action = .{ .link_alt = 3 } } },
    };
    for (cases) |case| {
        try testing.expectEqual(case.want, plan(&character, case.stored, case.session));
    }
}

test "plan: an owner hash that differs only in case or length has changed hands" {
    const character = testCharacter(90000001, "hashA");
    for ([_][]const u8{ "hasha", "hashA1", "hash" }) |other| {
        const stored = try testStored(7, other);
        const got = plan(&character, &stored, null);
        try testing.expect(got.unlink);
        try testing.expectEqual(Action.create_user, got.action);
    }
}

test "decodeStored: a row read back is checked field by field" {
    var user: [8]u8 = undefined;
    std.mem.writeInt(i64, &user, 42, .big);
    const at_max = hashes(owner_hash_size_max);
    const stored = try decodeStored(&user, at_max);
    try testing.expectEqual(@as(UserId, 42), stored.user);
    try testing.expectEqualStrings(at_max, stored.ownerHashSlice());

    try testing.expectError(error.UserIdInvalid, decodeStored(null, "hashA"));
    try testing.expectError(error.UserIdInvalid, decodeStored(user[0..4], "hashA"));
    for ([_]i64{ 0, -1, std.math.minInt(i64) }) |value| {
        std.mem.writeInt(i64, &user, value, .big);
        try testing.expectError(error.UserIdInvalid, decodeStored(&user, "hashA"));
    }
    std.mem.writeInt(i64, &user, std.math.maxInt(i64), .big);
    try testing.expectEqual(@as(UserId, std.math.maxInt(i64)), (try decodeStored(&user, "hashA")).user);

    const refused = [_][]const u8{ "", hashes(owner_hash_size_max + 1), "has h", "hash\x7f", "hash\x1f", "h\xc3\xa9" };
    for (refused) |owner_hash| {
        try testing.expectError(error.OwnerHashInvalid, decodeStored(&user, owner_hash));
    }
    try testing.expectError(error.OwnerHashInvalid, decodeStored(&user, null));
    // The user is checked before the owner hash.
    try testing.expectError(error.UserIdInvalid, decodeStored(null, null));
}

test "characterId: int8's range, and no further" {
    try testing.expectEqual(@as(i64, 1), try characterId(1));
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), try characterId(std.math.maxInt(i64)));
    try testing.expectError(error.CharacterIdInvalid, characterId(@as(u64, std.math.maxInt(i64)) + 1));
    try testing.expectError(error.CharacterIdInvalid, characterId(std.math.maxInt(u64)));
}

test "parameters: each statement's values, written as an extended query" {
    const character = testCharacter(90000001, "hashA");
    const stored = try testStored(7, "hashB");
    var buffer: [2048]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);

    const find = try findParameters(&character);
    try testing.expectEqual(@as(i64, 90000001), find[0].?.int8);
    _ = try query.startExtended(&writer, Find, &find);

    const create = try createParameters(&character);
    try testing.expectEqualStrings("hashA", create[1].?.text);
    try testing.expectEqualStrings("Test Pilot", create[2].?.text);
    _ = try query.startExtended(&writer, CreateUser, &create);

    const link_alt = try linkParameters(&character, 7);
    try testing.expectEqual(@as(i64, 7), link_alt[1].?.int8);
    try testing.expectEqualStrings("hashA", link_alt[2].?.text);
    _ = try query.startExtended(&writer, LinkAlt, &link_alt);

    // Unlink deletes only while the row holds the hash it was read with, not the token's.
    const unlink = try unlinkParameters(&character, &stored);
    try testing.expectEqualStrings("hashB", unlink[1].?.text);
    try testing.expectEqual(@as(i64, 7), unlink[2].?.int8);
    _ = try query.startExtended(&writer, Unlink, &unlink);

    try testing.expectError(error.UserIdInvalid, linkParameters(&character, 0));
    try testing.expectError(error.UserIdInvalid, linkParameters(&character, @as(u64, std.math.maxInt(i64)) + 1));
    const too_big = testCharacter(@as(u64, std.math.maxInt(i64)) + 1, "hashA");
    try testing.expectError(error.CharacterIdInvalid, findParameters(&too_big));
    try testing.expectError(error.CharacterIdInvalid, createParameters(&too_big));
    try testing.expectError(error.CharacterIdInvalid, linkParameters(&too_big, 7));
    try testing.expectError(error.CharacterIdInvalid, unlinkParameters(&too_big, &stored));
}

test "schema: the table checks match the token's limits" {
    const owner_check = std.fmt.comptimePrint("octet_length(owner_hash) BETWEEN 1 AND {d}", .{jwt.owner_hash_size_max});
    const name_check = std.fmt.comptimePrint("octet_length(name) BETWEEN 1 AND {d}", .{jwt.name_size_max});
    try testing.expect(std.mem.find(u8, schema_sql, owner_check) != null);
    try testing.expect(std.mem.find(u8, schema_sql, name_check) != null);
    const main_check = "FOREIGN KEY (id, main_character_id)\n    REFERENCES characters (user_id, character_id) " ++
        "ON DELETE SET NULL (main_character_id)";
    try testing.expect(std.mem.endsWith(u8, schema_sql, main_check));
}

test "schema: the cap's trigger counts against the per-user limit and raises the app's code" {
    const limit = std.fmt.comptimePrint("WHERE user_id = NEW.user_id) >= {d} THEN", .{characters_per_user_max});
    try testing.expect(std.mem.find(u8, characters_cap_sql, limit) != null);
    try testing.expect(std.mem.find(u8, characters_cap_sql, "USING ERRCODE = '" ++ characters_full_sqlstate ++ "'") != null);
    // The lock comes before the count, so racing inserts count one after the other.
    try testing.expect(std.mem.find(u8, characters_cap_sql, "USING ERRCODE = '" ++ characters_isolation_sqlstate ++ "'") != null);
    const isolation = std.mem.find(u8, characters_cap_sql, "<> 'read committed' THEN").?;
    const lock = std.mem.find(u8, characters_cap_sql, "FOR NO KEY UPDATE").?;
    try testing.expect(isolation < lock);
    try testing.expect(lock < std.mem.find(u8, characters_cap_sql, "count(*)").?);
    try testing.expect(std.mem.endsWith(u8, characters_cap_sql, "BEFORE INSERT ON characters\n" ++
        "    FOR EACH ROW EXECUTE FUNCTION characters_per_user_check()"));
    // Both codes sit in a class left to applications, and differ.
    for ([_]*const [5]u8{ characters_full_sqlstate, characters_isolation_sqlstate }) |code| {
        try testing.expect((code[0] >= '5' and code[0] <= '9') or (code[0] >= 'I' and code[0] <= 'Z'));
        for (code) |byte| try testing.expect(std.ascii.isDigit(byte) or std.ascii.isUpper(byte));
        for ([_][]const u8{ "53", "54", "55", "57", "58", "HV", "P0", "XX" }) |class| {
            try testing.expect(!std.mem.eql(u8, code[0..2], class));
        }
    }
    try testing.expect(!std.mem.eql(u8, characters_full_sqlstate, characters_isolation_sqlstate));
}

test "statements: the guards that keep a race from linking wrongly" {
    try testing.expect(std.mem.find(u8, Unlink.text, "WHERE character_id = $1 AND owner_hash = $2 AND user_id = $3 " ++
        "RETURNING user_id, character_id)") != null);
    try testing.expect(std.mem.find(u8, LinkAlt.text, "WHERE id = $2 AND main_character_id IS NULL") != null);
    try testing.expect(std.mem.startsWith(u8, CreateUser.text, "WITH created AS (INSERT INTO users (main_character_id) VALUES ($1)"));
}

test "decodeListed: a list row read back is checked field by field" {
    var id: [8]u8 = undefined;
    std.mem.writeInt(i64, &id, 90000001, .big);
    const yes = [_]u8{1};
    const no = [_]u8{0};
    const row = try decodeListed(&id, "Ann Bee", &yes, null);
    try testing.expectEqual(@as(u64, 90000001), row.id);
    try testing.expectEqualStrings("Ann Bee", row.nameSlice());
    try testing.expect(row.main);
    try testing.expect(!(try decodeListed(&id, "Ann Bee", &no, null)).main);

    try testing.expectError(error.CharacterIdInvalid, decodeListed(null, "Ann Bee", &yes, null));
    try testing.expectError(error.CharacterIdInvalid, decodeListed(id[0..4], "Ann Bee", &yes, null));
    for ([_]i64{ 0, -1, std.math.minInt(i64) }) |value| {
        var bad: [8]u8 = undefined;
        std.mem.writeInt(i64, &bad, value, .big);
        try testing.expectError(error.CharacterIdInvalid, decodeListed(&bad, "Ann Bee", &yes, null));
    }
    for ([_][]const u8{ "", " Ann", "Ann\x01", hashes(name_size_max + 1) }) |name| {
        try testing.expectError(error.NameInvalid, decodeListed(&id, name, &yes, null));
    }
    try testing.expectError(error.NameInvalid, decodeListed(&id, null, &yes, null));
    for ([_][]const u8{ "", &.{2}, &.{ 1, 0 } }) |flag| {
        try testing.expectError(error.MainFlagInvalid, decodeListed(&id, "Ann Bee", flag, null));
    }
    try testing.expectError(error.MainFlagInvalid, decodeListed(&id, "Ann Bee", null, null));
    // The ID is checked before the name, and the name before the flag.
    try testing.expectError(error.CharacterIdInvalid, decodeListed(null, null, null, null));
    try testing.expectError(error.NameInvalid, decodeListed(&id, null, null, null));
    // A label read back is kept, and one the app would refuse fails the row.
    try testing.expectEqualStrings("Account 3", (try decodeListed(&id, "Ann Bee", &yes, "Account 3")).label.slice());
    try testing.expectEqual(@as(u8, 0), (try decodeListed(&id, "Ann Bee", &yes, null)).label.len);
    for ([_][]const u8{ "", " Account", "a\nb" }) |text| {
        try testing.expectError(error.LabelInvalid, decodeListed(&id, "Ann Bee", &yes, text));
    }
    // The flag is checked before the label.
    try testing.expectError(error.MainFlagInvalid, decodeListed(&id, "Ann Bee", null, ""));
}

test "decodeScopes, decodeFeatures: a token's scopes and a user's features read back" {
    const zero: [8]u8 = @splat(0);
    // A token's scopes keep only the bits the app knows; a negative is refused.
    var field: [8]u8 = undefined;
    std.mem.writeInt(i64, &field, 0b100 | (1 << 40), .big);
    try testing.expectEqual(@as(u64, 0b100), try decodeScopes(&field));
    std.mem.writeInt(i64, &field, -1, .big);
    try testing.expectError(error.ScopesInvalid, decodeScopes(&field));
    try testing.expectError(error.ScopesInvalid, decodeScopes(null));
    // Features must all be the table's.
    std.mem.writeInt(i64, &field, 0b10, .big);
    try testing.expectEqual(@as(u64, 0b10), try decodeFeatures(&field));
    std.mem.writeInt(i64, &field, 0b100_0000_0000, .big);
    try testing.expectError(error.FeaturesInvalid, decodeFeatures(&field));
    try testing.expectError(error.FeaturesInvalid, decodeFeatures(null));
    try testing.expectEqual(@as(u64, 0), try decodeScopes(&zero));
    try testing.expectEqual(@as(u64, 0), try decodeFeatures(&zero));
}

test "SetLabel: limited to the user's own characters, with an empty label stored as NULL" {
    const account_label = try label.parse("Account 3");
    const set = try labelParameters(7, 90000001, &account_label);
    try testing.expectEqual(@as(i64, 7), set[0].?.int8);
    try testing.expectEqual(@as(i64, 90000001), set[1].?.int8);
    try testing.expectEqualStrings("Account 3", set[2].?.text);
    const none = try label.parse("  ");
    const cleared = try labelParameters(7, 90000001, &none);
    try testing.expect(cleared[2] == null);
    try testing.expectError(error.UserIdInvalid, labelParameters(@as(u64, std.math.maxInt(i64)) + 1, 1, &account_label));
    try testing.expectError(error.CharacterIdInvalid, labelParameters(7, @as(u64, std.math.maxInt(i64)) + 1, &account_label));
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    _ = try query.startExtended(&writer, SetLabel, &set);
    _ = try query.startExtended(&writer, SetLabel, &cleared);
    try testing.expect(std.mem.endsWith(u8, SetLabel.text, "WHERE user_id = $1 AND character_id = $2 RETURNING name"));
}

test "schema: the label column repeats the app's byte limit and trimming" {
    const check = std.fmt.comptimePrint("octet_length(label) BETWEEN 1 AND {d} AND label = btrim(label, ' ')", .{label.size_max});
    try testing.expect(std.mem.find(u8, label_sql, check) != null);
    try testing.expect(std.mem.startsWith(u8, label_sql, "ALTER TABLE characters ADD COLUMN label text"));
}

test "chooseParameters: the user and character as int8, and the update is limited to the user's own" {
    const parameters = try chooseParameters(7, 90000001);
    try testing.expectEqual(@as(i64, 7), parameters[0].?.int8);
    try testing.expectEqual(@as(i64, 90000001), parameters[1].?.int8);
    try testing.expectError(error.UserIdInvalid, chooseParameters(@as(u64, std.math.maxInt(i64)) + 1, 1));
    try testing.expectError(error.CharacterIdInvalid, chooseParameters(7, @as(u64, std.math.maxInt(i64)) + 1));
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    _ = try query.startExtended(&writer, ChooseMain, &parameters);
    try testing.expect(std.mem.find(u8, ChooseMain.text, "WHERE u.id = $1 AND c.user_id = $1 AND c.character_id = $2") != null);
}

test "RemoveCharacter: limited to the user's own characters but the main, with the user's row locked first" {
    const parameters = try chooseParameters(7, 90000002);
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    _ = try query.startExtended(&writer, RemoveCharacter, &parameters);
    try testing.expect(writer.written().len > RemoveCharacter.text.len);
    const lock = std.mem.find(u8, RemoveCharacter.text, "WHERE id = $1 FOR NO KEY UPDATE").?;
    const delete = std.mem.find(u8, RemoveCharacter.text, "DELETE FROM characters").?;
    try testing.expect(lock < delete);
    try testing.expect(std.mem.find(u8, RemoveCharacter.text, "c.user_id = $1 AND c.character_id = $2 " ++
        "AND c.character_id <> o.main_character_id") != null);
}

test "Unlink: a main that leaves hands over to the remaining character first by name" {
    try testing.expect(std.mem.startsWith(u8, Unlink.text, "WITH gone AS (DELETE FROM characters WHERE character_id = $1 " ++
        "AND owner_hash = $2 AND user_id = $3 "));
    // The promotion skips the deleted row and sorts as ListCharacters does.
    try testing.expect(std.mem.find(u8, Unlink.text, "c.character_id <> g.character_id " ++
        "ORDER BY c.name COLLATE \"C\", c.character_id LIMIT 1") != null);
    try testing.expect(std.mem.find(u8, Unlink.text, "u.main_character_id = g.character_id") != null);
    try testing.expect(std.mem.endsWith(u8, Unlink.text, "SELECT user_id FROM gone"));
}

test "listParameters: the user as int8, and ListCharacters asks for one row past the limit" {
    const parameters = try listParameters(7);
    try testing.expectEqual(@as(i64, 7), parameters[0].?.int8);
    try testing.expectError(error.UserIdInvalid, listParameters(@as(u64, std.math.maxInt(i64)) + 1));
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    _ = try query.startExtended(&writer, ListCharacters, &parameters);
    const limit = std.fmt.comptimePrint(" LIMIT {d}", .{characters_per_user_max + 1});
    try testing.expect(std.mem.endsWith(u8, ListCharacters.text, limit));
    try testing.expect(std.mem.find(u8, ListCharacters.text, "ORDER BY 3 DESC, c.label IS NULL, c.label COLLATE \"C\", " ++
        "c.name COLLATE \"C\", c.character_id") != null);
}
