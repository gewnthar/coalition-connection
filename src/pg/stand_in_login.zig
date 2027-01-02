//! The stand-in's answers to the login and the characters page: links, mains, removals,
//! labels, the character list and the sealed refresh token. Their functions take the
//! stand-in (stand_in.zig) as `self`. Like it, they import nothing but std.

const std = @import("std");
const assert = std.debug.assert;
const stand_in = @import("stand_in.zig");
const stand_in_account = @import("stand_in_account.zig");
const stand_in_shopping = @import("stand_in_shopping.zig");
const stand_in_stockpiles = @import("stand_in_stockpiles.zig");

const Error = stand_in.Error;
const Output = stand_in.Output;
const Users = stand_in.Users;
const bindValues = stand_in.bindValues;
const bound_size_max = stand_in.bound_size_max;
const characters_full_sqlstate = stand_in.characters_full_sqlstate;
const idRow = stand_in.idRow;
const store_parameters = stand_in.store_parameters;
const token_bytes_max = stand_in.token_bytes_max;

/// Keeps a token store's Bind values, for its Sync: the character, the key ID and the
/// sealed parts, each its binary type at its length.
pub fn bindToken(self: anytype, body: []const u8) Error!void {
    assert(self.extended == .store_token);
    self.bound_token = .{};
    var values: [store_parameters]?[]const u8 = @splat(null);
    if (try bindValues(body, &values) != store_parameters) return error.Malformed;
    var lengths: [store_parameters]usize = undefined;
    for (values, &lengths) |value, *length| length.* = (value orelse return error.Malformed).len;
    if (lengths[0] != 8 or lengths[1] != 2 or lengths[2] != 2) return error.Malformed;
    if (lengths[3] != 24 or lengths[4] != 16) return error.Malformed;
    if (lengths[5] == 0 or lengths[5] > token_bytes_max) return error.Malformed;
    if (lengths[6] != 8 or lengths[7] != 8) return error.Malformed;
    if (!stand_in_account.auditDetailAllowed(values[8].?)) return error.Malformed;
    const character = std.mem.readInt(i64, values[0].?[0..8], .big);
    if (character <= 0) return error.Malformed;
    const scopes = std.mem.readInt(i64, values[6].?[0..8], .big);
    const user = std.mem.readInt(i64, values[7].?[0..8], .big);
    // The column's check: a token holds some scope.
    if (scopes <= 0 or user <= 0) return error.Malformed;
    const token = &self.bound_token;
    token.* = .{
        .character = character,
        .version = std.mem.readInt(i16, values[1].?[0..2], .big),
        .key_id = std.mem.readInt(i16, values[2].?[0..2], .big),
        .len = @intCast(lengths[5]),
        .scopes = scopes,
        .user = user,
    };
    @memcpy(&token.nonce, values[3].?);
    @memcpy(&token.tag, values[4].?);
    @memcpy(token.ciphertext[0..token.len], values[5].?);
    assert(std.mem.eql(u8, token.ciphertextSlice(), values[5].?));
}

/// A token store, against the store: a new row, or the character's row replaced when the
/// new token holds every scope the stored one does, with its audit entry; the character's
/// ID comes back when it was stored. A character Postgres doesn't hold breaks the foreign
/// key (23503).
pub fn storeToken(self: anytype, out: *Output) Error!void {
    assert(self.state == .ready);
    assert(self.extended == .store_token);
    self.extended = .unknown;
    const store = self.users orelse {
        try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
        return out.ready();
    };
    try out.message('1', "");
    try out.message('2', "");
    try out.message('T', "\x00\x01character_id\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01");
    const bound = self.bound_token;
    self.bound_token = .{};
    // A Sync with no Bind of its own: Postgres would refuse the unbound portal.
    if (bound.character == 0) return error.Malformed;
    var stored = false;
    const refused: ?*const [5]u8 = refused: {
        if (store.token_refusal) |code| break :refused code;
        if (store.characterRow(bound.character) == null) break :refused "23503";
        const row = store.tokenRow(bound.character) orelse for (&store.tokens) |*free| {
            if (free.character == 0) break free;
        } else break :refused "53100";
        // The conflict's WHERE: a fuller stored token stays.
        if (row.character != 0 and (row.scopes & bound.scopes) != row.scopes) break :refused null;
        const stores = row.stores;
        row.* = bound;
        row.user = 0;
        row.stores = stores + 1;
        stored = true;
        store.audits += 1;
        store.audit_actor = bound.user;
        store.audit_subject = bound.user;
        const action = "access.granted";
        @memcpy(store.audit_action[0..action.len], action);
        store.audit_action_len = action.len;
        break :refused null;
    };
    if (stored) try idRow(out, bound.character);
    if (refused) |code| {
        try out.begin('E');
        try out.string("SERROR");
        try out.bytes("C");
        try out.string(code);
        try out.bytes("Mrefused\x00\x00");
        out.finish();
    } else try out.message('C', if (stored) "SELECT 1\x00" else "SELECT 0\x00");
    try out.ready();
    assert(self.extended == .unknown and self.bound_token.character == 0);
}

/// A login statement, against the store: refused as a syntax error without one.
pub fn login(self: anytype, out: *Output) Error!void {
    assert(self.state == .ready);
    const kind = self.extended;
    self.extended = .unknown;
    const store = self.users orelse {
        try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
        return out.ready();
    };
    try out.message('1', "");
    try out.message('2', "");
    try out.message('T', rowDescription(kind));
    const refused: ?*const [5]u8 = switch (kind) {
        .find_character => try findCharacter(self, store, out),
        .create_user => try createUser(self, store, out),
        .link_alt => try linkAlt(self, store, out),
        .unlink => try unlinkCharacter(self, store, out),
        .name_main => try nameMain(self, store, out),
        .list_characters => try listCharacters(self, store, out),
        .my_characters => try listMine(self, store, out),
        .inventory_who, .planets_who, .dens_who, .contracts_who, .projects_who => try listInventoryWho(self, store, out, whoFeature(kind)),
        .industry_who => try listIndustryWho(self, store, out),
        .today_needs => try listToday(self, store, out),
        .fleets_page => try fleetsPage(self, store, out),
        .fleets_ask => try fleetsAsk(self, store, out),
        .fleets_commander => try fleetsCommander(self, store, out),
        .shopping_lists, .shopping_make, .shopping_copy, .shopping_rename, .shopping_delete, .shopping_amount, .shopping_remove, .shopping_add_types, .shopping_add_named, .shopping_head, .shopping_things => try stand_in_shopping.answer(self, &store.shopping, out, kind),
        .stockpiles_read, .stockpiles_make, .stockpiles_rename, .stockpiles_delete, .stockpiles_place, .stockpiles_alerts, .stockpiles_characters, .stockpiles_thing, .stockpiles_remove, .stockpiles_add_types, .stockpiles_add_named, .stockpiles_add_list, .stockpiles_to_list, .stockpiles_head, .stockpiles_counted, .stockpiles_things, .stockpiles_find => try stand_in_stockpiles.answer(self, store, out, kind),
        // Nothing read and no plans: an add or a remove names the person's character.
        .my_detail, .my_plan, .inventory_rows, .inventory_sums, .planets_lines, .dens_lines, .industry_jobs, .contract_rows, .project_rows => null,
        .plan_add, .plan_remove => try nameOwned(self, store, out),
        .notes_read => try readNotes(self, store, out),
        .alerts_choose => try chooseAlerts(self, store, out),
        .alerts_seen => null, // The stand-in keeps no alerts: no mark names one of theirs.
        .choose_main => try chooseMain(self, store, out),
        .remove_character => try removeCharacter(self, store, out),
        .set_label => try setLabel(self, store, out),
        .set_features => try setFeatures(self, store, out),
        .remove_access => try removeAccess(self, store, out),
        .read_account => try stand_in_account.readAccount(self, store, out),
        .read_setup => try stand_in_account.readSetup(self, store, out),
        .save_account => try stand_in_account.saveAccount(self, store, out),
        .read_leave => try stand_in_account.readLeave(self, store, out),
        .save_leave => try stand_in_account.saveLeave(self, store, out),
        .append_audit => try stand_in_account.appendAudit(self, store, out),
        .list_leaves => try stand_in_account.listLeaves(self, store, out),
        .list_inactive => try stand_in_account.listInactive(self, store, out),
        .list_availability => try stand_in_account.listAvailability(self, store, out),
        else => unreachable,
    };
    try reply(out, refused);
}

/// The RowDescription of a login statement's answer.
fn rowDescription(kind: anytype) []const u8 {
    comptime assert(@typeInfo(@TypeOf(kind)) == .@"enum");
    comptime assert(std.enums.values(@TypeOf(kind)).len > 8);
    @setEvalBranchQuota(20_000);
    const column = "\x00\x00\x00\x00\x00\x00\x00";
    const int8 = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
    const text = "\x00\x00\x00\x19\xff\xff\xff\xff\xff\xff\x00\x01";
    return switch (kind) {
        .find_character => "\x00\x02user_id" ++ column ++ int8 ++ "owner_hash" ++ column ++ text,
        .name_main, .choose_main, .remove_character, .set_label, .set_features, .remove_access, .plan_add, .plan_remove => "\x00\x01name" ++ column ++ text,
        .list_characters => "\x00\x06character_id" ++ column ++ int8 ++ "name" ++ column ++ text ++
            "coalesce" ++ column ++ "\x00\x00\x00\x10\x00\x01\xff\xff\xff\xff\x00\x01" ++
            "label" ++ column ++ text ++ "coalesce" ++ column ++ int8 ++ "features" ++ column ++ int8,
        .read_setup => comptime describe(setup_types),
        .fleets_page => comptime describe("88888t"),
        .fleets_ask => comptime describe("bbbb"),
        .fleets_commander => comptime describe("8"),
        .shopping_lists, .shopping_make, .shopping_copy, .shopping_rename, .shopping_delete, .shopping_amount, .shopping_remove, .shopping_add_types, .shopping_add_named, .shopping_head, .shopping_things => stand_in_shopping.rowDescription(kind),
        .stockpiles_read, .stockpiles_make, .stockpiles_rename, .stockpiles_delete, .stockpiles_place, .stockpiles_alerts, .stockpiles_characters, .stockpiles_thing, .stockpiles_remove, .stockpiles_add_types, .stockpiles_add_named, .stockpiles_add_list, .stockpiles_to_list, .stockpiles_head, .stockpiles_counted, .stockpiles_things, .stockpiles_find => stand_in_stockpiles.rowDescription(kind),
        .read_account => comptime describe(account_types),
        .save_account, .save_leave, .append_audit => "\x00\x01id" ++ column ++ int8,
        .read_leave => "\x00\x03leave_start" ++ column ++ int8 ++ "leave_end" ++ column ++ int8 ++ "leave_note" ++ column ++ text,
        .list_leaves => "\x00\x06name" ++ column ++ text ++ "count" ++ column ++ int8 ++ "leave_start" ++ column ++ int8 ++ "leave_end" ++ column ++ int8 ++ "leave_note" ++ column ++ text ++ "total" ++ column ++ int8,
        .list_inactive => comptime describe(inactive_types),
        .list_availability => "\x00\x05timezone" ++ column ++ text ++ "availability" ++ column ++ text ++ "name" ++ column ++ text ++ "leave_start" ++ column ++ int8 ++ "leave_end" ++ column ++ int8,
        .my_characters => comptime describe(my_list_types),
        .my_detail => comptime describe(my_detail_types),
        .my_plan => comptime describe(my_plan_types),
        .inventory_who, .planets_who, .dens_who, .contracts_who, .projects_who => comptime describe(inventory_who_types),
        .contract_rows => comptime describe(contract_row_types),
        .project_rows => comptime describe(project_row_types),
        .inventory_rows => comptime describe(inventory_row_types),
        .inventory_sums => comptime describe(inventory_sums_types),
        .planets_lines => comptime describe(planets_line_types),
        .industry_who => comptime describe(industry_who_types),
        .today_needs => comptime describe(today_types),
        .industry_jobs => comptime describe(industry_job_types),
        .dens_lines => comptime describe(dens_line_types),
        .notes_read => comptime describe(notes_read_types),
        else => "\x00\x01user_id" ++ column ++ int8,
    };
}

/// The statement's end: refused with `refused`'s SQLSTATE, or done.
fn reply(out: *Output, refused: ?*const [5]u8) Error!void {
    assert(out.length > 0);
    if (refused) |code| {
        assert(code[0] >= '0' and code[0] <= 'Z');
        try out.begin('E');
        try out.string("SERROR");
        try out.bytes("C");
        try out.string(code);
        try out.bytes("Mrefused\x00\x00");
        out.finish();
    } else try out.message('C', "DONE\x00");
    try out.ready();
}

pub fn findCharacter(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const row = store.characterRow(try self.boundId(0)) orelse return null;
    assert(row.owner_len > 0);
    try out.begin('D');
    try out.int(i16, 2);
    try out.int(i32, 8);
    try out.int(i64, row.user);
    try out.int(i32, row.owner_len);
    try out.bytes(row.ownerSlice());
    out.finish();
    return null;
}

pub fn createUser(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const id = try self.boundId(0);
    if (store.characterRow(id) != null) return "23505";
    // Room for both rows first: the statement makes both or neither.
    if (!store.hasRoom()) return "53100";
    const owner = try self.boundText(1);
    const name = try self.boundText(2);
    const user = store.newUser(id).?;
    assert(store.link(id, user, owner, name));
    try idRow(out, user);
    return null;
}

pub fn linkAlt(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const id = try self.boundId(0);
    const owner_of = try self.boundId(1);
    assert(id > 0 and owner_of > 0);
    // The cap's trigger runs before the unique and foreign key checks, so a full user
    // is refused first; a user that doesn't exist counts no characters.
    if (store.full(owner_of)) return characters_full_sqlstate;
    if (store.characterRow(id) != null) return "23505";
    const user = store.userRow(owner_of) orelse return "23503";
    if (!store.link(id, owner_of, try self.boundText(2), try self.boundText(3))) return "53100";
    if (user.main == 0) user.main = id;
    try idRow(out, owner_of);
    return null;
}

pub fn unlinkCharacter(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const row = store.characterRow(try self.boundId(0)) orelse return null;
    const owner = try self.boundText(1);
    const owner_of = try self.boundId(2);
    assert(row.id > 0 and owner_of > 0);
    if (row.user != owner_of or !std.mem.eql(u8, row.ownerSlice(), owner)) return null;
    store.unlink(row);
    try idRow(out, owner_of);
    return null;
}

pub fn nameMain(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const user = store.userRow(try self.boundId(0)) orelse return null;
    const id = try self.boundId(1);
    if (user.main == 0) {
        const row = store.characterRow(id) orelse return "23503";
        if (row.user != user.id) return "23503";
        user.main = id;
    }
    // The login's own statement sets the last login (migration 19), at the store's clock.
    user.last_login = store.clock;
    // The main is one of the user's own characters: the two-column foreign key.
    if (user.main == 0) return null;
    const main = store.characterRow(user.main) orelse return null;
    assert(main.user == user.id);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, main.name_len);
    try out.bytes(main.nameSlice());
    out.finish();
    return null;
}

/// `RemoveCharacter`: the character goes, with its token, when it is one of the user's
/// and not their main, and its name comes back; otherwise no row and nothing changes.
pub fn removeCharacter(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const owner_of = try self.boundId(0);
    const id = try self.boundId(1);
    if (store.refuse_remove) {
        store.refuse_remove = false;
        return "57014";
    }
    const user = store.userRow(owner_of) orelse return null;
    const row = store.characterRow(id) orelse return null;
    // `<>` against a NULL main is never true: a user with no main removes nothing.
    if (row.user != owner_of or user.main == 0 or user.main == id) return null;
    var name: [bound_size_max]u8 = undefined;
    const name_len = row.name_len;
    @memcpy(name[0..name_len], row.nameSlice());
    const main = user.main;
    store.unlink(row);
    // Removing an alt never moves the main.
    assert(user.main == main and store.characterRow(id) == null);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, name_len);
    try out.bytes(name[0..name_len]);
    out.finish();
    return null;
}

/// `ChooseMain`: the character becomes the user's main when it is one of theirs, and
/// its name comes back; otherwise no row and nothing changes.
pub fn chooseMain(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const owner_of = try self.boundId(0);
    const id = try self.boundId(1);
    if (store.refuse_choose) {
        store.refuse_choose = false;
        return "57014";
    }
    const user = store.userRow(owner_of) orelse return null;
    const row = store.characterRow(id) orelse return null;
    if (row.user != owner_of) return null;
    user.main = id;
    assert(user.id == row.user);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, row.name_len);
    try out.bytes(row.nameSlice());
    out.finish();
    return null;
}

/// `SetLabel`: the character's label becomes the bound one (NULL clears it) when it is
/// one of the user's, and its name comes back; otherwise no row and nothing changes.
/// The bound character's name when it is the bound person's ($1, $2), else no row.
pub fn nameOwned(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const owner_of = try self.boundId(0);
    const id = try self.boundId(1);
    const row = store.characterRow(id) orelse return null;
    if (row.user != owner_of) return null;
    assert(row.name_len > 0);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, row.name_len);
    try out.bytes(row.nameSlice());
    out.finish();
    return null;
}

pub fn setLabel(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const owner_of = try self.boundId(0);
    const id = try self.boundId(1);
    if (store.refuse_label) {
        store.refuse_label = false;
        return "57014";
    }
    const row = store.characterRow(id) orelse return null;
    if (row.user != owner_of) return null;
    if (self.bound_len[2]) |len| {
        // The column's check: a label is never empty, and its outer spaces are trimmed.
        const label = self.bound[2][0..len];
        if (len == 0 or label[0] == ' ' or label[len - 1] == ' ') return "23514";
        @memcpy(row.label[0..len], label);
    }
    row.label_len = self.bound_len[2];
    assert(row.label_len == null or row.label_len.? > 0);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, row.name_len);
    try out.bytes(row.nameSlice());
    out.finish();
    return null;
}

/// The user's chosen features made the bound set, an audit entry for each feature
/// chosen or dropped, and the main's name back when the user has one.
pub fn setFeatures(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const owner_of = try self.boundId(0);
    const bytes = try self.boundText(1);
    if (bytes.len != 8) return error.Malformed;
    const set = std.mem.readInt(i64, bytes[0..8], .big);
    // Bits 1 to 62 only, as generate_series(1, 62) reads them.
    if (set < 0 or (set & 1) != 0) return error.Malformed;
    if (store.refuse_features) {
        store.refuse_features = false;
        return "57014";
    }
    // The foreign key: a user Postgres doesn't hold can't choose.
    const user = store.userRow(owner_of) orelse return if (set == 0) null else "23503";
    const changed: u64 = @intCast(user.features ^ set);
    user.features = set;
    // One entry per feature chosen and per feature dropped, as the CTE writes them.
    const added = changed & @as(u64, @intCast(set));
    if (added != 0) featuresAudit(store, owner_of, "feature.chosen", @popCount(added));
    if ((changed & ~added) != 0) featuresAudit(store, owner_of, "feature.dropped", @popCount(changed & ~added));
    // The user's character with the lowest ID.
    var lowest: ?*const Users.Character = null;
    for (&store.characters) |*row| {
        if (row.id == 0 or row.user != owner_of) continue;
        if (lowest == null or row.id < lowest.?.id) lowest = row;
    }
    const first = lowest orelse return null;
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, first.name_len);
    try out.bytes(first.nameSlice());
    out.finish();
    return null;
}

/// The notifications page's head row for person $1: timezone, read mark 0, chosen kinds and
/// features; no alerts, which the stand-in doesn't keep. No row for a person it doesn't hold.
pub fn readNotes(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const id = try self.boundId(0);
    const user = store.userRowConst(id) orelse return null;
    assert(user.id == id);
    try out.begin('D');
    try out.int(i16, notes_read_types.len);
    try out.int(i32, 2);
    try out.int(i16, 0);
    if (user.timezoneSlice()) |zone| {
        try out.int(i32, @intCast(zone.len));
        try out.bytes(zone);
    } else try out.int(i32, -1);
    for ([_]i64{ 0, user.alert_kinds, user.features, user.alert_emails }) |value| {
        try out.int(i32, 8);
        try out.int(i64, value);
    }
    // The stand-in keeps no contact addresses: an email can't reach anyone.
    try out.int(i32, -1);
    try out.int(i32, 2);
    try out.int(i16, 0);
    // Nor any webhook: none is set.
    try out.int(i32, 2);
    try out.int(i16, 0);
    try out.int(i32, 8);
    try out.int(i64, user.alert_discord);
    // Nor any contracts list: none was given up.
    try out.int(i32, 8);
    try out.int(i64, 0);
    out.finish();
    return null;
}

/// Person $1's chosen alert kinds become the set $2; the one row counts the kinds changed.
pub fn chooseAlerts(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const owner_of = try self.boundId(0);
    const bytes = try self.boundText(1);
    if (bytes.len != 8) return error.Malformed;
    const set = std.mem.readInt(i64, bytes[0..8], .big);
    if (set < 0 or (set & 1) != 0) return error.Malformed;
    const emailed_bytes = try self.boundText(2);
    if (emailed_bytes.len != 8) return error.Malformed;
    const asked = std.mem.readInt(i64, emailed_bytes[0..8], .big);
    // Negative keeps the stored choices, within the kinds kept.
    const emailed = if (asked < 0) user_emails: {
        const row = store.userRowConst(owner_of) orelse break :user_emails 0;
        break :user_emails row.alert_emails & set;
    } else asked;
    // Only a kind chosen is chosen by email, as the statement's callers promise.
    if ((emailed & ~set) != 0) return error.Malformed;
    const discord_bytes = try self.boundText(3);
    if (discord_bytes.len != 8) return error.Malformed;
    const discord = std.mem.readInt(i64, discord_bytes[0..8], .big);
    if (discord < 0 or (discord & ~set) != 0) return error.Malformed;
    // The foreign key: a user Postgres doesn't hold can't choose.
    const user = store.userRow(owner_of) orelse return if (set == 0) null else "23503";
    const changed: u64 = @intCast(user.alert_kinds ^ set);
    // An email choice changed on a kind kept is an entry of its own.
    const emails_changed: u64 = @intCast((user.alert_emails ^ emailed) & user.alert_kinds & set);
    const chosen_by_email: u64 = @intCast(emailed & ~user.alert_kinds);
    const discord_changed: u64 = @intCast((user.alert_discord ^ discord) & user.alert_kinds & set);
    const chosen_to_discord: u64 = @intCast(discord & ~user.alert_kinds);
    user.alert_kinds = set;
    user.alert_emails = emailed;
    user.alert_discord = discord;
    assert(user.id == owner_of);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, 8);
    try out.int(i64, @popCount(changed) + @popCount(emails_changed) + @popCount(chosen_by_email) +
        @popCount(discord_changed) + @popCount(chosen_to_discord));
    out.finish();
    return null;
}

/// The bound character's token deleted when the character is the bound user's, with its
/// audit entry, and its name back when it is theirs.
pub fn removeAccess(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const owner_of = try self.boundId(0);
    const id = try self.boundId(1);
    if (store.refuse_features) {
        store.refuse_features = false;
        return "57014";
    }
    const row = store.characterRow(id) orelse return null;
    if (row.user != owner_of) return null;
    if (store.tokenRow(id)) |token| {
        token.* = .{};
        featuresAudit(store, owner_of, "access.removed", 1);
    }
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, row.name_len);
    try out.bytes(row.nameSlice());
    out.finish();
    return null;
}

/// `count` audit entries of `action` by `user` about themselves.
fn featuresAudit(store: *Users, user: i64, action: []const u8, count: u32) void {
    assert(action.len <= bound_size_max);
    assert(count > 0);
    store.audits += count;
    store.audit_actor = user;
    store.audit_subject = user;
    @memcpy(store.audit_action[0..action.len], action);
    store.audit_action_len = @intCast(action.len);
}

/// The column types of the My characters statements (src/users/my_characters.zig, whose
/// tests check these against them), one letter each: b bool, 2 int2, 8 int8, t text. The
/// stand-in is built on its own, so it can't import them.
pub const my_list_types = "8tt8t8t888t2888t8tb8tt88bt" ++ "88b" ++ "88b" ++ "88b" ++ "88b" ++ "88b" ++ "888b" ++ "88b" ++ "t";
pub const my_detail_types = "28t22888";
/// The column types of a training plan's read (src/users/training.zig `Plan`).
pub const my_plan_types = "828222" ++ "2ttt22222";
/// The column types of the inventory page's statements (src/users/inventory.zig, whose
/// tests check these against them).
pub const inventory_who_types = "8t8b88b82";
pub const inventory_row_types = "8ttt828t8ttb822b888t88";
/// And of its totals (src/users/inventory_value.zig).
pub const inventory_sums_types = "28tt88888";
/// The column types of the notifications page's read (src/users/notifications.zig, whose
/// tests check these against it).
pub const notes_read_types = "2t8888t2288";
/// The feature whose tick lets inventory be read (src/esi/inventory_store.zig).
pub const inventory_feature_id: u6 = 3;
/// The feature whose tick lets planets be read (src/esi/planets_store.zig).
pub const planets_feature_id: u6 = 4;
/// The feature whose tick lets mercenary dens be read (src/esi/dens_store.zig).
pub const dens_feature_id: u6 = 8;
/// The column types of the dens page's lines (src/users/dens.zig, whose tests check these
/// against them).
pub const dens_line_types = "288888t2882828882";
/// The features whose ticks let contracts and corporation projects be read
/// (src/esi/contracts_store.zig, src/esi/projects_store.zig).
pub const contracts_feature_id: u6 = 5;
pub const projects_feature_id: u6 = 6;
/// The column types of the contracts and projects pages' rows (src/users/contracts.zig,
/// whose tests check these against them); their characters' are the inventory page's.
pub const contract_row_types = "8t2t8t8t8t8888288";
pub const project_row_types = "8tt288888";
/// The column types of the planets page's lines (src/users/planets.zig); its characters'
/// are the inventory page's.
pub const planets_line_types = "2882828888t888888";
/// The column types of the industry overview's characters and jobs (src/users/industry.zig,
/// whose tests check these against them).
pub const industry_who_types = "8tt8tbb88b88b2222222888888888";
pub const industry_job_types = "8228t88";
/// The column types of the front page's list (src/users/today.zig, whose tests check these
/// against it).
pub const today_types = "8t8tttttttttb";
/// The column types of the setup checklist's read (src/users/setup.zig, whose tests check
/// these against it).
pub const setup_types = "tbb8t88";
/// The column types of who hasn't been seen (src/admin/inactivity.zig, whose stand-in test
/// checks these against it).
pub const inactive_types = "tt8b888888b8888888";
/// `ReadAccount`'s columns (src/users/account.zig): text, int8 or bool.
pub const account_types = "tt88b88888t";
/// The feature whose tick lets every part be read (src/esi/character_store.zig).
pub const my_feature_id: u6 = 1;
/// The feature whose tick lets industry jobs be read (src/esi/industry_jobs_store.zig).
pub const industry_feature_id: u6 = 7;

/// A RowDescription for `types`, each column named "c", in binary format.
pub fn describe(comptime types: []const u8) []const u8 {
    var bytes: []const u8 = &.{ 0, @intCast(types.len) };
    for (types) |letter| {
        const oid: i32, const size: i16 = switch (letter) {
            'b' => .{ 16, 1 },
            '2' => .{ 21, 2 },
            '8' => .{ 20, 8 },
            't' => .{ 25, -1 },
            else => unreachable,
        };
        var field: [20]u8 = undefined;
        field[0] = 'c';
        @memset(field[1..8], 0);
        std.mem.writeInt(i32, field[8..12], oid, .big);
        std.mem.writeInt(i16, field[12..14], size, .big);
        std.mem.writeInt(i32, field[14..18], -1, .big);
        std.mem.writeInt(i16, field[18..20], 1, .big);
        bytes = bytes ++ field[0..20] ++ "";
    }
    return bytes;
}

/// Whether person `user` has a character among the first admins, the IDs bound at `at`
/// joined by commas. The stand-in keeps no fleet commanders' rows: only a first admin is
/// one.
fn firstAdmin(self: anytype, store: *Users, user: i64, at: u32) Error!bool {
    assert(self.state == .ready);
    assert(user > 0);
    const text = try self.boundText(at);
    var ids = std.mem.splitScalar(u8, text, ',');
    var count: u32 = 0;
    while (ids.next()) |digits| : (count += 1) {
        if (count > text.len) return error.Malformed;
        const id = std.fmt.parseInt(i64, digits, 10) catch continue;
        for (&store.characters) |*row| {
            if (row.id == id and row.user == user) return true;
        }
    }
    return false;
}

/// The fleets page's read (src/users/fats_page.zig): the permission, then each of the
/// person's characters with its token's scopes, no ask and no record.
fn fleetsPage(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const user = try self.boundId(0);
    assert(user > 0);
    const admin = try firstAdmin(self, store, user, 1);
    try fleetsRow(out, 0, @intFromBool(admin), @intFromBool(admin), 0, "");
    for (&store.characters) |*row| {
        if (row.id == 0 or row.user != user) continue;
        const held: i64 = if (store.tokenRowConst(row.id)) |token| token.scopes else -1;
        try fleetsRow(out, 1, row.id, held, 0, row.nameSlice());
    }
    return null;
}

fn fleetsRow(out: *Output, kind: i64, a: i64, b: i64, c: i64, text: []const u8) Error!void {
    assert(kind >= 0 and kind <= 2);
    assert(text.len <= std.math.maxInt(i32));
    try out.begin('D');
    try out.int(i16, 6);
    for ([_]i64{ kind, a, b, c, 0 }) |value| {
        try out.int(i32, 8);
        try out.int(i64, value);
    }
    try out.int(i32, @intCast(text.len));
    try out.bytes(text);
    out.finish();
}

/// A Record (src/users/fats.zig `Ask`): a first admin, the character theirs, its token with
/// the fleet scope; the stand-in keeps no ask.
fn fleetsAsk(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const user = try self.boundId(0);
    const character = try self.boundId(2);
    const commander = try firstAdmin(self, store, user, 1);
    var own = false;
    for (&store.characters) |*row| {
        if (row.id == character and row.user == user) own = true;
    }
    const granted = own and if (store.tokenRowConst(character)) |token| (token.scopes & (1 << 16)) != 0 else false;
    try out.begin('D');
    try out.int(i16, 4);
    for ([_]bool{ commander, own, granted, commander and own and granted }) |flag| {
        try out.int(i32, 1);
        try out.bytes(&.{@intFromBool(flag)});
    }
    out.finish();
    assert(character >= 0);
    return null;
}

/// The admin person page's commander form (src/users/fats.zig `SetCommander`): -1 unless
/// the person is a first admin. The stand-in keeps no commanders' rows, so a give changes
/// one and a take none.
fn fleetsCommander(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const user = try self.boundId(0);
    const subject = try self.boundId(2);
    const give = try self.boundBool(3);
    assert(user > 0 and subject > 0);
    const admin = try firstAdmin(self, store, user, 1);
    const answer: i64 = if (!admin) -1 else @intFromBool(give);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, 8);
    try out.int(i64, answer);
    out.finish();
    return null;
}

/// The feature whose tick a page's list of characters shows: the inventory's, the planets'
/// or the dens'.
fn whoFeature(kind: anytype) u6 {
    const result: u6 = switch (kind) {
        .planets_who => planets_feature_id,
        .dens_who => dens_feature_id,
        .contracts_who => contracts_feature_id,
        .projects_who => projects_feature_id,
        else => inventory_feature_id,
    };
    assert(result == inventory_feature_id or kind != .inventory_who);
    assert(result != inventory_feature_id or kind == .inventory_who);
    return result;
}

/// The inventory or planets page's characters: person $1's, each with its name, token's
/// scopes and the person's tick of `feature`, and nothing read.
pub fn listInventoryWho(self: anytype, store: *Users, out: *Output, feature: u6) Error!?*const [5]u8 {
    assert(self.state == .ready);
    assert(feature == inventory_feature_id or feature == planets_feature_id or feature == dens_feature_id or
        feature == contracts_feature_id or feature == projects_feature_id);
    const owner_of = try self.boundId(0);
    const user = store.userRowConst(owner_of) orelse return null;
    assert(user.id == owner_of);
    const ticked = (user.features & (@as(i64, 1) << feature)) != 0;
    for (&store.characters) |*row| {
        if (row.id == 0 or row.user != owner_of) continue;
        try out.begin('D');
        try out.int(i16, @intCast(inventory_who_types.len));
        try out.int(i32, 8);
        try out.int(i64, row.id);
        try out.int(i32, row.name_len);
        try out.bytes(row.nameSlice());
        if (store.tokenRowConst(row.id)) |held| {
            try out.int(i32, 8);
            try out.int(i64, held.scopes);
        } else try out.int(i32, -1);
        try out.int(i32, 1);
        try out.bytes(&.{@intFromBool(ticked)});
        // The read's esi_reads row, then the shown read and its failure: none.
        try out.int(i32, -1);
        try out.int(i32, -1);
        try out.int(i32, 1);
        try out.bytes(&.{0});
        try out.int(i32, -1);
        try out.int(i32, -1);
        out.finish();
    }
    return null;
}

/// The industry overview's characters: person $1's, each with its name, label, token's
/// scopes and the person's two ticks, and nothing read: no levels and no jobs.
/// The front page's list: each of the person's characters, in the store's order, with
/// its token, the person's two ticks, how many stockpiles are short, and nothing read: no queue, jobs, plan, contracts,
/// dens or colonies.
pub fn listToday(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    assert(today_types.len == 13);
    if (store.refuse_today) {
        store.refuse_today = false;
        return "57014";
    }
    const owner_of = try self.boundId(0);
    const user = store.userRowConst(owner_of) orelse return null;
    // The two ticks, how many stockpiles are short, and no timezone: at most 15 bytes.
    var head_buffer: [16]u8 = undefined;
    const short = stand_in_stockpiles.shortOf(&store.stockpiles, owner_of);
    const my = (user.features & (@as(i64, 1) << my_feature_id)) != 0;
    const industry = (user.features & (@as(i64, 1) << industry_feature_id)) != 0;
    const head = std.fmt.bufPrint(&head_buffer, "{d},{d},{d},", .{ @intFromBool(my), @intFromBool(industry), short }) catch
        return error.OutputFull;
    assert(head.len >= 6 and head[head.len - 1] == ',');
    const empty = [_][]const u8{ "0,0,0,", ",,,,,,", "0,0,0,0,0,0,0,0,", "0,0", ",0,0", "0,,0,", "0,", "0," };
    for (&store.characters) |*row| {
        if (row.id == 0 or row.user != owner_of) continue;
        try out.begin('D');
        try out.int(i16, @intCast(today_types.len));
        try out.int(i32, 8);
        try out.int(i64, row.id);
        try out.int(i32, row.name_len);
        try out.bytes(row.nameSlice());
        if (store.tokenRowConst(row.id)) |held| {
            try out.int(i32, 8);
            try out.int(i64, held.scopes);
        } else try out.int(i32, -1);
        // No timezone: the head ends at its third comma.
        try out.int(i32, @intCast(head.len));
        try out.bytes(head);
        for (empty) |text| {
            try out.int(i32, @intCast(text.len));
            try out.bytes(text);
        }
        try out.int(i32, 1);
        try out.bytes(&.{0});
        out.finish();
    }
    return null;
}

pub fn listIndustryWho(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    assert(industry_who_types.len == 29);
    const owner_of = try self.boundId(0);
    const user = store.userRowConst(owner_of) orelse return null;
    // In the statement's order: by label (none last), then name and ID, as bytes.
    var last: ?*const Users.Character = null;
    var sent: u32 = 0;
    while (nextIndustryWho(store, owner_of, last)) |row| : (sent += 1) {
        assert(sent < store.characters.len);
        last = row;
        try out.begin('D');
        try out.int(i16, @intCast(industry_who_types.len));
        try out.int(i32, 8);
        try out.int(i64, row.id);
        try out.int(i32, row.name_len);
        try out.bytes(row.nameSlice());
        if (row.labelSlice()) |label| {
            try out.int(i32, @intCast(label.len));
            try out.bytes(label);
        } else try out.int(i32, -1);
        if (store.tokenRowConst(row.id)) |held| {
            try out.int(i32, 8);
            try out.int(i64, held.scopes);
        } else try out.int(i32, -1);
        try out.int(i32, -1); // No timezone.
        for ([_]u6{ my_feature_id, industry_feature_id }) |feature| {
            try out.int(i32, 1);
            try out.bytes(&.{@intFromBool((user.features & (@as(i64, 1) << feature)) != 0)});
        }
        // The skills' and the jobs' esi_reads rows, then the levels: none.
        for (0..2) |_| {
            try out.int(i32, -1);
            try out.int(i32, -1);
            try out.int(i32, 1);
            try out.bytes(&.{0});
        }
        for (0..7) |_| try out.int(i32, -1);
        // The counts: no jobs; and no training plan.
        for (0..9) |_| {
            try out.int(i32, 8);
            try out.int(i64, 0);
        }
        out.finish();
    }
    return null;
}

/// Whether `a` comes before `b` in the industry overview's order.
fn industryBefore(a: *const Users.Character, b: *const Users.Character) bool {
    assert(a.id > 0 and b.id > 0);
    assert(a.id != b.id);
    const left = a.labelSlice();
    const right = b.labelSlice();
    if ((left == null) != (right == null)) return right == null;
    if (left != null and !std.mem.eql(u8, left.?, right.?)) return std.mem.order(u8, left.?, right.?) == .lt;
    const by_name = std.mem.order(u8, a.nameSlice(), b.nameSlice());
    if (by_name != .eq) return by_name == .lt;
    return a.id < b.id;
}

/// The person's character that follows `last` in the overview's order, or the first.
fn nextIndustryWho(store: *const Users, owner_of: i64, last: ?*const Users.Character) ?*const Users.Character {
    assert(owner_of > 0);
    var best: ?*const Users.Character = null;
    for (&store.characters) |*row| {
        if (row.id == 0 or row.user != owner_of) continue;
        if (last) |before| if (row == before or !industryBefore(before, row)) continue;
        if (best == null or industryBefore(row, best.?)) best = row;
    }
    assert(best == null or last == null or industryBefore(last.?, best.?));
    return best;
}

/// The My characters list: person $1's characters, or only character $2 when it isn't 0,
/// each with its name, label, token's scopes and the person's tick, and nothing read.
pub fn listMine(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const owner_of = try self.boundId(0);
    const only_bytes = try self.boundText(1);
    if (only_bytes.len != 8) return error.Malformed;
    const only = std.mem.readInt(i64, only_bytes[0..8], .big);
    const user = store.userRowConst(owner_of) orelse return null;
    const ticked = (user.features & (@as(i64, 1) << my_feature_id)) != 0;
    for (&store.characters) |*row| {
        if (row.id == 0 or row.user != owner_of or (only != 0 and row.id != only)) continue;
        try out.begin('D');
        try out.int(i16, @intCast(my_list_types.len));
        try out.int(i32, 8);
        try out.int(i64, row.id);
        try out.int(i32, row.name_len);
        try out.bytes(row.nameSlice());
        if (row.labelSlice()) |label| {
            try out.int(i32, @intCast(label.len));
            try out.bytes(label);
        } else try out.int(i32, -1);
        // Affiliation, state, queue and names: none.
        for (0..15) |_| try out.int(i32, -1);
        try out.int(i32, 1);
        try out.bytes(&.{0});
        for (0..4) |_| try out.int(i32, -1);
        if (store.tokenRowConst(row.id)) |held| {
            try out.int(i32, 8);
            try out.int(i64, held.scopes);
        } else try out.int(i32, -1);
        try out.int(i32, 1);
        try out.bytes(&.{@intFromBool(ticked)});
        if (user.timezoneSlice()) |zone| {
            try out.int(i32, @intCast(zone.len));
            try out.bytes(zone);
        } else try out.int(i32, -1);
        for (0..5) |_| {
            try out.int(i32, -1);
            try out.int(i32, -1);
            try out.int(i32, 1);
            try out.bytes(&.{0});
        }
        // Industry jobs: none running or done, the person's tick, nothing read.
        for (0..2) |_| {
            try out.int(i32, 8);
            try out.int(i64, 0);
        }
        try out.int(i32, -1);
        try out.int(i32, 1);
        try out.bytes(&.{@intFromBool((user.features & (@as(i64, 1) << industry_feature_id)) != 0)});
        try out.int(i32, -1);
        try out.int(i32, -1);
        try out.int(i32, 1);
        try out.bytes(&.{0});
        // No inventory read shown.
        try out.int(i32, -1);
        out.finish();
    }
    return null;
}

/// The user's characters, as `ListCharacters` sorts them: the main first, then grouped
/// by label byte for byte with those with none last, then by name byte for byte, then
/// by ID.
pub fn listCharacters(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const owner_of = try self.boundId(0);
    if (store.refuse_list) {
        store.refuse_list = false;
        return "57014";
    }
    // The join: a user Postgres doesn't hold has no rows.
    const user = store.userRowConst(owner_of) orelse return null;
    const main = user.main;
    var picked: [Users.characters_max]*const Users.Character = undefined;
    var count: u32 = 0;
    for (&store.characters) |*row| {
        if (row.id == 0 or row.user != owner_of) continue;
        // Insertion: shift every row that sorts after this one up a place.
        var at = count;
        while (at > 0 and listsBefore(row, picked[at - 1], main)) : (at -= 1) picked[at] = picked[at - 1];
        picked[at] = row;
        count += 1;
    }
    assert(count == store.countOf(owner_of));
    for (picked[0..count]) |row| {
        try out.begin('D');
        try out.int(i16, 6);
        try out.int(i32, 8);
        try out.int(i64, row.id);
        try out.int(i32, row.name_len);
        try out.bytes(row.nameSlice());
        try out.int(i32, 1);
        try out.bytes(&.{@intFromBool(row.id == main)});
        if (row.labelSlice()) |label| {
            try out.int(i32, @intCast(label.len));
            try out.bytes(label);
        } else try out.int(i32, -1);
        const token: i64 = if (store.tokenRowConst(row.id)) |held| held.scopes else 0;
        try out.int(i32, 8);
        try out.int(i64, token);
        try out.int(i32, 8);
        try out.int(i64, user.features);
        out.finish();
    }
    return null;
}

fn listsBefore(a: *const Users.Character, b: *const Users.Character, main: i64) bool {
    assert(a.id > 0 and b.id > 0);
    assert(a.id != b.id);
    if ((a.id == main) != (b.id == main)) return a.id == main;
    if (a.id != main) {
        const a_label = a.labelSlice();
        const b_label = b.labelSlice();
        if ((a_label == null) != (b_label == null)) return b_label == null;
        if (a_label != null) switch (std.mem.order(u8, a_label.?, b_label.?)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        };
    }
    return switch (std.mem.order(u8, a.nameSlice(), b.nameSlice())) {
        .lt => true,
        .gt => false,
        .eq => a.id < b.id,
    };
}
