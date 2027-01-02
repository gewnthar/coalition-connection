//! The stand-in's answers to the account page, the leave of absence and the audit log, and
//! the admin lists read from them. Their functions take the stand-in (stand_in.zig) as
//! `self`. Like it, they import nothing but std.

const std = @import("std");
const assert = std.debug.assert;
const stand_in = @import("stand_in.zig");

const Error = stand_in.Error;
const Output = stand_in.Output;
const Users = stand_in.Users;
const bound_max = stand_in.bound_max;
const idRow = stand_in.idRow;
const leave_list_days_ahead = stand_in.leave_list_days_ahead;
const leave_list_rows_max = stand_in.leave_list_rows_max;
const inactive_rows_max = stand_in.inactive_rows_max;
const leave_note_size_max = stand_in.leave_note_size_max;
const leave_seconds_max = stand_in.leave_seconds_max;
const leave_time_max = stand_in.leave_time_max;

/// `ReadAccount`: the user's timezone, availability and what leadership sees, or no row
/// for a user it doesn't hold.
pub fn readAccount(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const row = store.userRow(try self.boundId(0)) orelse return null;
    assert(row.id > 0);
    try out.begin('D');
    try out.int(i16, 11);
    for ([_]?[]const u8{ row.timezoneSlice(), row.availabilitySlice() }) |field| {
        if (field) |bytes| {
            try out.int(i32, @intCast(bytes.len));
            try out.bytes(bytes);
        } else try out.int(i32, -1);
    }
    // What leadership sees: no time in game is recorded here, so only the sign-in, the
    // check-in and whether Last time in game is ticked.
    try optionalInt(out, row.last_login);
    try optionalInt(out, row.last_checkin);
    try out.int(i32, 1);
    try out.bytes(&.{@intFromBool((row.features & 4) != 0)});
    // No time in game, and no fleets: their last one and their months.
    for (0..6) |_| try out.int(i32, -1);
    out.finish();
    return null;
}

/// `ReadSetup`: user $1's timezone, two flags and features on every row, then each character's
/// name and token scopes, by name byte for byte and then by ID; one row with a NULL name
/// for a user with no character, and none for a user it doesn't hold.
pub fn readSetup(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const id = try self.boundId(0);
    if (store.refuse_setup) {
        store.refuse_setup = false;
        return "57014";
    }
    const user = store.userRowConst(id) orelse return null;
    const contact = store.contactRow(id);
    const confirmed = if (contact) |row| row.confirmed != null else false;
    var picked: [Users.characters_max]*const Users.Character = undefined;
    var count: u32 = 0;
    for (&store.characters) |*row| {
        if (row.id == 0 or row.user != id) continue;
        // Insertion by name, then ID: the stand-in holds a few dozen rows.
        var at = count;
        while (at > 0 and setupBefore(row, picked[at - 1])) : (at -= 1) picked[at] = picked[at - 1];
        picked[at] = row;
        count += 1;
    }
    // Sorted: each picked row comes after the one before it.
    if (count > 1) for (1..count) |at| assert(!setupBefore(picked[at], picked[at - 1]));
    if (count == 0) try setupRow(out, user, confirmed, null, 0);
    for (picked[0..count]) |row| {
        const scopes: i64 = if (store.tokenRowConst(row.id)) |held| held.scopes else 0;
        try setupRow(out, user, confirmed, row, scopes);
    }
    return null;
}

fn setupBefore(a: *const Users.Character, b: *const Users.Character) bool {
    assert(a.id > 0 and b.id > 0);
    assert(a.user == b.user);
    const order = std.mem.order(u8, a.nameSlice(), b.nameSlice());
    return order == .lt or (order == .eq and a.id < b.id);
}

fn setupRow(out: *Output, user: *const Users.User, confirmed: bool, character: ?*const Users.Character, scopes: i64) Error!void {
    assert(user.id > 0);
    assert(character == null or character.?.user == user.id);
    assert(character != null or scopes == 0);
    try out.begin('D');
    try out.int(i16, 7);
    if (user.timezoneSlice()) |zone| {
        try out.int(i32, @intCast(zone.len));
        try out.bytes(zone);
    } else try out.int(i32, -1);
    for ([_]bool{ user.availability_len != null, confirmed }) |flag| {
        try out.int(i32, 1);
        try out.bytes(&.{@intFromBool(flag)});
    }
    try out.int(i32, 8);
    try out.int(i64, user.features);
    if (character) |row| {
        try out.int(i32, row.name_len);
        try out.bytes(row.nameSlice());
    } else try out.int(i32, -1);
    try out.int(i32, 8);
    try out.int(i64, scopes);
    // The stand-in keeps no alerts: none is new.
    try out.int(i32, 8);
    try out.int(i64, 0);
    out.finish();
}

/// `SaveAccount`: the user's timezone and availability become the bound ones (NULL
/// clears either) and the user's ID comes back, or no row for a user it doesn't hold.
/// Migration 6's checks, repeated below, refuse a value the app couldn't read back.
pub fn saveAccount(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const id = try self.boundId(0);
    if (store.refuse_account) {
        store.refuse_account = false;
        return "57014";
    }
    const row = store.userRow(id) orelse return null;
    const timezone: ?[]const u8 = if (self.bound_len[1]) |len| self.bound[1][0..len] else null;
    const availability: ?[]const u8 = if (self.bound_len[2]) |len| self.bound[2][0..len] else null;
    if (!timezoneAllowed(timezone) or !availabilityAllowed(availability)) return "23514";
    if (self.bound_len[1]) |len| @memcpy(row.timezone[0..len], self.bound[1][0..len]);
    if (self.bound_len[2]) |len| @memcpy(row.availability[0..len], self.bound[2][0..len]);
    row.timezone_len = self.bound_len[1];
    row.availability_len = self.bound_len[2];
    assert(row.id == id);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, 8);
    try out.int(i64, row.id);
    out.finish();
    return null;
}

/// `ReadLeave`: the user's leave, its times as int8 seconds, or no row for a user it
/// doesn't hold.
pub fn readLeave(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const row = store.userRow(try self.boundId(0)) orelse return null;
    assert(row.id > 0);
    try out.begin('D');
    try out.int(i16, 3);
    for ([_]?i64{ row.leave_start, row.leave_end }) |field| {
        if (field) |seconds| {
            try out.int(i32, 8);
            try out.int(i64, seconds);
        } else try out.int(i32, -1);
    }
    if (row.leaveNoteSlice()) |note| {
        try out.int(i32, @intCast(note.len));
        try out.bytes(note);
    } else try out.int(i32, -1);
    out.finish();
    return null;
}

/// `SaveLeave`: the user's leave becomes the bound one (all NULL clears it) and the
/// user's ID comes back, or no row for a user it doesn't hold. Migration 7's check,
/// repeated below, refuses a leave the app couldn't read back.
pub fn saveLeave(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const id = try self.boundId(0);
    if (store.refuse_leave) {
        store.refuse_leave = false;
        return "57014";
    }
    const row = store.userRow(id) orelse return null;
    const leave_start = try boundSeconds(self, 1);
    const leave_end = try boundSeconds(self, 2);
    const note: ?[]const u8 = if (self.bound_len[3]) |len| self.bound[3][0..len] else null;
    if (!leaveAllowed(leave_start, leave_end, note)) return "23514";
    row.leave_start = leave_start;
    row.leave_end = leave_end;
    if (note) |bytes| @memcpy(row.leave_note[0..bytes.len], bytes);
    row.leave_note_len = self.bound_len[3];
    assert(row.id == id);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, 8);
    try out.int(i64, row.id);
    out.finish();
    return null;
}

/// The audit log's INSERT: the entry is counted, its actor, action and detail kept, and its
/// ID (the count) comes back. The table's checks, repeated: an actor above zero, an
/// action of 1 to 48 bytes of dot-separated lowercase words, a subject NULL or above
/// zero, a detail of at most 1024 bytes with no control character.
pub fn appendAudit(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const actor = try self.boundId(0);
    const action = try self.boundText(1);
    if (store.refuse_audit) {
        store.refuse_audit = false;
        return "57014";
    }
    if (!auditActionAllowed(action)) return "23514";
    const subject: i64 = if (self.bound_len[2] != null) try self.boundId(2) else 0;
    const detail = try self.boundText(3);
    if (!auditDetailAllowed(detail)) return "23514";
    store.audits += 1;
    store.audit_detail_len = @intCast(@min(detail.len, store.audit_detail.len));
    @memcpy(store.audit_detail[0..store.audit_detail_len], detail[0..store.audit_detail_len]);
    store.audit_actor = actor;
    store.audit_subject = subject;
    @memcpy(store.audit_action[0..action.len], action);
    store.audit_action_len = @intCast(action.len);
    try idRow(out, store.audits);
    return null;
}

/// The do-not-kick list: users with a main whose leave runs at the bound second or
/// starts within the window, soonest back first, then by name byte for byte, then by
/// ID, at most the list's rows, each with how many match in all.
pub fn listLeaves(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const now = try self.boundId(0);
    if (store.refuse_view) {
        store.refuse_view = false;
        return "57014";
    }
    var picked: [Users.users_max]*const Users.User = undefined;
    var count: u32 = 0;
    for (&store.users) |*row| {
        if (row.id == 0 or row.main == 0) continue;
        const start = row.leave_start orelse continue;
        if (row.leave_end.? <= now or start > now + leave_list_days_ahead * 86_400) continue;
        var at = count;
        while (at > 0 and store.leaveBefore(row, picked[at - 1])) : (at -= 1) picked[at] = picked[at - 1];
        picked[at] = row;
        count += 1;
    }
    assert(count <= Users.users_max);
    for (picked[0..@min(count, leave_list_rows_max)]) |row| {
        const name = store.characterRowConst(row.main).?.nameSlice();
        try out.begin('D');
        try out.int(i16, 6);
        try out.int(i32, @intCast(name.len));
        try out.bytes(name);
        for ([_]i64{ store.countOf(row.id), row.leave_start.?, row.leave_end.? }) |value| {
            try out.int(i32, 8);
            try out.int(i64, value);
        }
        if (row.leaveNoteSlice()) |note| {
            try out.int(i32, @intCast(note.len));
            try out.bytes(note);
        } else try out.int(i32, -1);
        try out.int(i32, 8);
        try out.int(i64, count);
        out.finish();
    }
    return null;
}

/// Who hasn't been seen: users with a main last seen at or before the bound cutoff, or
/// never, longest unseen first (never first), then by name byte for byte and by ID, a page
/// of them from the bound row. The stand-in keeps no corporations and no times in game:
/// a person's time is their last login here.
pub fn listInactive(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const now = try self.boundId(0);
    const cutoff = now - try self.boundId(1);
    const offset_bytes = try self.boundText(2);
    if (offset_bytes.len != 8) return error.Malformed;
    const offset = std.mem.readInt(i64, offset_bytes[0..8], .big);
    if (offset < 0) return error.Malformed;
    // What counts as seen: no time in game is recorded here, so each reads the same.
    const seen = try self.boundText(3);
    if (seen.len != 2 or seen[0] != 0 or seen[1] > 2) return error.Malformed;
    if (store.refuse_view) {
        store.refuse_view = false;
        return "57014";
    }
    var picked: [Users.users_max]*const Users.User = undefined;
    var count: u32 = 0;
    for (&store.users) |*row| {
        if (row.id == 0 or row.main == 0) continue;
        if (row.last_login) |time| if (time > cutoff) continue;
        var at = count;
        while (at > 0 and store.unseenBefore(row, picked[at - 1])) : (at -= 1) picked[at] = picked[at - 1];
        picked[at] = row;
        count += 1;
    }
    assert(count <= Users.users_max);
    const first: u32 = @intCast(@min(offset, count));
    for (picked[first..@min(count, first + inactive_rows_max)]) |row| {
        const name = store.characterRowConst(row.main).?.nameSlice();
        const on_leave = row.leave_end != null and row.leave_end.? > now;
        try out.begin('D');
        try out.int(i16, 18);
        try out.int(i32, @intCast(name.len));
        try out.bytes(name);
        try out.int(i32, -1);
        try optionalInt(out, row.last_login);
        try out.int(i32, 1);
        try out.bytes(&.{@intFromBool((row.features & 4) != 0)});
        try out.int(i32, -1);
        try optionalInt(out, if (on_leave) row.leave_start else null);
        try optionalInt(out, if (on_leave) row.leave_end else null);
        try optionalInt(out, row.last_checkin);
        try optionalInt(out, count);
        try optionalInt(out, row.id);
        const contact = store.contactRow(row.id);
        try out.int(i32, 1);
        try out.bytes(&.{@intFromBool(if (contact) |found| found.leadership and found.confirmed != null else false)});
        // No time in game is recorded here: no stretches, nor when recording began.
        for (0..3) |_| try out.int(i32, -1);
        // The stand-in keeps no fleets: no last one, no start of recording, none counted.
        for (0..2) |_| try out.int(i32, -1);
        for (0..2) |_| try optionalInt(out, 0);
        out.finish();
    }
    return null;
}

fn optionalInt(out: *Output, value: ?i64) Error!void {
    if (value) |number| {
        try out.int(i32, 8);
        try out.int(i64, number);
    } else try out.int(i32, -1);
}

/// The availability overview: every user with a main, by timezone (NULL last) byte for
/// byte, then by ID: their timezone, availability and main's name.
pub fn listAvailability(self: anytype, store: *Users, out: *Output) Error!?*const [5]u8 {
    assert(self.state == .ready);
    assert(self.bound_len[0] == null); // The statement binds nothing.
    if (store.refuse_view) {
        store.refuse_view = false;
        return "57014";
    }
    var picked: [Users.users_max]*const Users.User = undefined;
    var count: u32 = 0;
    for (&store.users) |*row| {
        if (row.id == 0 or row.main == 0) continue;
        var at = count;
        while (at > 0 and zoneBefore(row, picked[at - 1])) : (at -= 1) picked[at] = picked[at - 1];
        picked[at] = row;
        count += 1;
    }
    for (picked[0..count]) |row| {
        const name = store.characterRowConst(row.main).?.nameSlice();
        try out.begin('D');
        try out.int(i16, 5);
        for ([_]?[]const u8{ row.timezoneSlice(), row.availabilitySlice(), name }) |field| {
            if (field) |bytes| {
                try out.int(i32, @intCast(bytes.len));
                try out.bytes(bytes);
            } else try out.int(i32, -1);
        }
        for ([_]?i64{ row.leave_start, row.leave_end }) |field| try optionalInt(out, field);
        out.finish();
    }
    assert(count <= Users.users_max);
    return null;
}

/// A bound int8 of any value, or null for NULL.
pub fn boundSeconds(self: anytype, at: u32) Error!?i64 {
    assert(at > 0 and at < bound_max); // Parameter 0 is the user's ID.
    const len = self.bound_len[at] orelse return null;
    if (len != 8) return error.Malformed;
    const value = std.mem.readInt(i64, self.bound[at][0..8], .big);
    assert(self.state == .ready);
    return value;
}

/// The audit log's action check (src/storage/audit.zig), repeated since the stand-in can't
/// import the app: 1 to 48 bytes matching '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*$'.
pub fn auditActionAllowed(action: []const u8) bool {
    if (action.len == 0 or action.len > 48) return false;
    var word_start = true;
    for (action) |byte| {
        const letter = byte >= 'a' and byte <= 'z';
        if (word_start) {
            if (!letter) return false;
            word_start = false;
        } else if (byte == '.') {
            word_start = true;
        } else if (!letter and !std.ascii.isDigit(byte) and byte != '_') return false;
    }
    assert(action[0] >= 'a' and action[0] <= 'z');
    return !word_start;
}

/// The audit log's detail check, repeated: at most 1024 bytes and no character
/// '[[:cntrl:]]' matches (C0, DEL, and the C1 code points as UTF-8).
pub fn auditDetailAllowed(detail: []const u8) bool {
    if (detail.len > 1024) return false;
    if (!std.unicode.utf8ValidateSlice(detail)) return false;
    for (detail, 0..) |byte, index| {
        if (byte < 0x20 or byte == 0x7f) return false;
        if (byte == 0xc2 and detail[index + 1] <= 0x9f) return false;
    }
    assert(detail.len <= 1024);
    return true;
}

/// Whether user `a` comes before `b` in `ListAvailability`'s order: by timezone byte for
/// byte with NULL last, then by ID.
fn zoneBefore(a: *const Users.User, b: *const Users.User) bool {
    assert(a.id > 0 and b.id > 0);
    assert(a.id != b.id);
    const a_zone = a.timezoneSlice() orelse return b.timezoneSlice() == null and a.id < b.id;
    const b_zone = b.timezoneSlice() orelse return true;
    return switch (std.mem.order(u8, a_zone, b_zone)) {
        .lt => true,
        .gt => false,
        .eq => a.id < b.id,
    };
}

/// Whether `a` comes before `b` in `ListCharacters`'s order, for a user whose main is `main`.
/// Migration 6's timezone check (users/account.zig), which the stand-in repeats since it
/// can't import the app: NULL, or 1 to 64 bytes of letters, digits, '/', '_', '+' and '-'.
fn timezoneAllowed(value: ?[]const u8) bool {
    const name = value orelse return true;
    if (name.len == 0 or name.len > 64) return false;
    for (name) |byte| {
        const allowed = std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '_' or byte == '+' or byte == '-';
        if (!allowed) return false;
    }
    assert(name.len <= 64);
    assert(name[0] != ' ');
    return true;
}

/// "HHMM" with HH 00 to 23 and MM 00 to 59, as migration 6 spells a time; its minute.
fn standInTime(text: []const u8) ?u16 {
    assert(text.len == 4);
    for (text) |digit| if (!std.ascii.isDigit(digit)) return null;
    const hours: u16 = (text[0] - '0') * 10 + (text[1] - '0');
    const minutes: u16 = (text[2] - '0') * 10 + (text[3] - '0');
    if (hours > 23 or minutes > 59) return null;
    assert(hours * 60 + minutes < 24 * 60);
    return hours * 60 + minutes;
}

/// One window, "HHMM-HHMM" with different times, or "-" where a day may be off.
fn standInItem(text: []const u8, off_allowed: bool) bool {
    if (off_allowed and std.mem.eql(u8, text, "-")) return true;
    if (text.len != 9 or text[4] != '-') return false;
    const start = standInTime(text[0..4]) orelse return false;
    const end = standInTime(text[5..9]) orelse return false;
    assert(start < 24 * 60 and end < 24 * 60);
    assert(text.len == 9);
    return start != end;
}

/// Migration 6's availability check: NULL, "d " and a window, or "w " and seven items.
fn availabilityAllowed(value: ?[]const u8) bool {
    const text = value orelse return true;
    if (text.len < 2 or text.len > 71) return false;
    if (std.mem.eql(u8, text[0..2], "d ")) return standInItem(text[2..], false);
    if (!std.mem.eql(u8, text[0..2], "w ")) return false;
    var parts = std.mem.splitScalar(u8, text[2..], ',');
    var count: u32 = 0;
    while (parts.next()) |part| : (count += 1) {
        if (count == 7 or !standInItem(part, true)) return false;
    }
    assert(count <= 7);
    assert(text.len <= 71);
    return count == 7;
}

/// Migration 7's check (users/leave.zig), which the stand-in repeats since it can't import
/// the app: all NULL, or a start from 1970 and an end up to `leave_time_max`, at most
/// `leave_seconds_max` after it, with no note or one of 1 to `leave_note_size_max` bytes
/// (valid UTF-8, as Postgres holds text) and no outer spaces.
fn leaveAllowed(leave_start: ?i64, leave_end: ?i64, note: ?[]const u8) bool {
    const first = leave_start orelse return leave_end == null and note == null;
    const last = leave_end orelse return false;
    if (first < 0 or last > leave_time_max) return false;
    if (last <= first or last - first > leave_seconds_max) return false;
    assert(first >= 0 and last <= leave_time_max);
    const text = note orelse return true;
    if (text.len == 0 or text.len > leave_note_size_max) return false;
    if (text[0] == ' ' or text[text.len - 1] == ' ') return false;
    return std.unicode.utf8ValidateSlice(text);
}
