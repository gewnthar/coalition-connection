//! The stand-in's answers to the contact email's statements. Their functions take the
//! stand-in (stand_in.zig) as `self`. Like it, they import nothing but std.

const std = @import("std");
const assert = std.debug.assert;
const stand_in = @import("stand_in.zig");

const Error = stand_in.Error;
const Output = stand_in.Output;
const Users = stand_in.Users;
const bindValues = stand_in.bindValues;
const bound_size_max = stand_in.bound_size_max;
const contact_address_size_max = stand_in.contact_address_size_max;
const contact_confirmations_max = stand_in.contact_confirmations_max;
const contact_confirmations_sqlstate = stand_in.contact_confirmations_sqlstate;
const idRow = stand_in.idRow;
const mail_message_size_max = stand_in.mail_message_size_max;
const mail_per_user_daily_max = stand_in.mail_per_user_daily_max;

/// A contact statement's Bind, kept for its Sync.
pub const ContactBound = struct {
    user: i64 = 0,
    sealed: ?Users.SealedAddress = null,
    hash: [32]u8 = @splat(0),
    mail: Users.SealedMail = .{},
    /// The install's daily cap a set binds for `mail_admit`.
    day_cap: i32 = 0,
    /// The choices a choices save binds.
    leadership: bool = false,
    alerts: bool = false,
};

pub fn writeSealed(out: *Output, sealed: ?Users.SealedAddress) Error!void {
    const held = sealed orelse {
        for (0..5) |_| try out.int(i32, -1);
        return;
    };
    try out.int(i32, 2);
    try out.int(i16, held.version);
    try out.int(i32, 2);
    try out.int(i16, held.key_id);
    try out.int(i32, 24);
    try out.bytes(&held.nonce);
    try out.int(i32, 16);
    try out.bytes(&held.tag);
    try out.int(i32, held.len);
    try out.bytes(held.ciphertext[0..held.len]);
}

/// `ReadContact`: both addresses, a pending one with its end and whether its link works;
/// no row for a user who never asked.
fn readContact(store: *Users, user: i64, out: *Output) Error!?*const [5]u8 {
    const row = store.contactRow(user) orelse return null;
    try out.begin('D');
    try out.int(i16, 14);
    try writeSealed(out, row.confirmed);
    try writeSealed(out, row.pending);
    if (row.pending != null) {
        try out.int(i32, 8);
        try out.int(i64, 1_800_000_000);
        try out.int(i32, 1);
        try out.bytes(if (row.live) "\x01" else "\x00");
    } else {
        try out.int(i32, -1);
        try out.int(i32, -1);
    }
    for ([_]bool{ row.leadership, row.alerts }) |choice| {
        try out.int(i32, 1);
        try out.bytes(if (choice) "\x01" else "\x00");
    }
    out.finish();
    return null;
}

/// One count row: what `Remove`, `SetChoices` and `TurnOff` return.
fn countRow(out: *Output, count: i64) Error!void {
    assert(count >= 0 and count <= 1);
    assert(out.open_at == null);
    try out.begin('D');
    try out.int(i16, 1);
    try out.int(i32, 8);
    try out.int(i64, count);
    out.finish();
}

/// `SetChoices`: both choices saved while an address is confirmed, an audit entry when
/// one changed; the count.
fn setChoices(store: *Users, bound: *const ContactBound, out: *Output) Error!?*const [5]u8 {
    assert(bound.user > 0);
    const audits = store.audits;
    defer assert(store.audits - audits <= 2);
    var count: i64 = 0;
    if (store.contactRow(bound.user)) |row| {
        if (row.confirmed != null) {
            // One entry for each choice that changed, as `changesLogged` writes them.
            if (row.leadership != bound.leadership) contactAudit(store, bound.user, "contact.choice");
            if (row.alerts != bound.alerts) contactAudit(store, bound.user, "contact.choice");
            row.leadership = bound.leadership;
            row.alerts = bound.alerts;
            count = 1;
        }
    }
    try countRow(out, count);
    return null;
}

/// `TurnOff`: the topic off when it was on, with its audit entry; the count.
fn turnOff(store: *Users, user: i64, leadership: bool, out: *Output) Error!?*const [5]u8 {
    assert(user > 0);
    const audits = store.audits;
    defer assert(store.audits - audits <= 1);
    var count: i64 = 0;
    if (store.contactRow(user)) |row| {
        const choice = if (leadership) &row.leadership else &row.alerts;
        if (choice.*) {
            choice.* = false;
            contactAudit(store, user, "contact.choice");
            count = 1;
        }
    }
    try countRow(out, count);
    return null;
}

/// `SetPending`: `contact_admit`'s daily confirmations, then the pending address, its
/// hash and a working link, and one queued email; the user's ID back. A user the store
/// doesn't hold breaks the foreign key.
fn setContact(store: *Users, bound: *const ContactBound, out: *Output) Error!?*const [5]u8 {
    if (store.userRow(bound.user) == null) return "23503";
    const row = store.contactRow(bound.user) orelse for (&store.contacts) |*free| {
        if (free.user == 0) break free;
    } else return "53100";
    if (row.user == bound.user and row.confirmations >= contact_confirmations_max) return contact_confirmations_sqlstate;
    // `mail_admit`: the install's cap over every email queued, then the person's day.
    if (store.contact_mails >= bound.day_cap) return "UM003";
    if (row.user == bound.user and row.mails >= mail_per_user_daily_max) return "UM002";
    row.user = bound.user;
    row.pending = bound.sealed.?;
    row.hash = bound.hash;
    row.live = true;
    row.confirmations += 1;
    row.mails += 1;
    store.contact_mails += 1;
    store.last_mail = bound.mail;
    try idRow(out, bound.user);
    return null;
}

/// `ReadPending`: the hash, the nonce and whether the link works; no row when nothing waits.
fn readPending(store: *Users, user: i64, out: *Output) Error!?*const [5]u8 {
    const row = store.contactRow(user) orelse return null;
    const pending = row.pending orelse return null;
    try out.begin('D');
    try out.int(i16, 3);
    try out.int(i32, 32);
    try out.bytes(&row.hash);
    try out.int(i32, 24);
    try out.bytes(&pending.nonce);
    try out.int(i32, 1);
    try out.bytes(if (row.live) "\x01" else "\x00");
    out.finish();
    return null;
}

/// `Confirm`: the pending address becomes the confirmed one when its token's hash is the bound
/// one and its link works, with its audit entry; the user's ID back, or no row.
fn confirmContact(store: *Users, bound: *const ContactBound, out: *Output) Error!?*const [5]u8 {
    const row = store.contactRow(bound.user) orelse return null;
    const pending = row.pending orelse return null;
    if (!row.live or !std.mem.eql(u8, &row.hash, &bound.hash)) return null;
    const action: []const u8 = if (row.confirmed == null) "contact.confirmed" else "contact.changed";
    row.confirmed = pending;
    row.pending = null;
    row.live = false;
    row.hash = @splat(0);
    contactAudit(store, bound.user, action);
    try idRow(out, bound.user);
    return null;
}

/// `Remove`: both addresses cleared, with its audit entry when there was one; the count.
fn removeContact(store: *Users, user: i64, out: *Output) Error!?*const [5]u8 {
    var count: i64 = 0;
    if (store.contactRow(user)) |row| {
        if (row.confirmed != null or row.pending != null) {
            row.confirmed = null;
            row.pending = null;
            row.live = false;
            row.hash = @splat(0);
            row.leadership = false;
            row.alerts = false;
            contactAudit(store, user, "contact.removed");
            count = 1;
        }
    }
    try countRow(out, count);
    return null;
}

fn contactAudit(store: *Users, user: i64, action: []const u8) void {
    assert(action.len <= bound_size_max);
    store.audits += 1;
    store.audit_actor = user;
    store.audit_subject = user;
    @memcpy(store.audit_action[0..action.len], action);
    store.audit_action_len = @intCast(action.len);
}

/// Keeps a contact statement's Bind values, for its Sync: the user, then for a set the
/// sealed address and the token's hash, for a confirmation the hash. The email a set
/// queues is only counted: nothing here opens it.
pub fn bindContact(self: anytype, body: []const u8) Error!void {
    var values: [16]?[]const u8 = @splat(null);
    const count = try bindValues(body, &values);
    const expected: u32 = switch (self.extended) {
        .read_contact, .read_pending, .remove_contact, .turn_off_leadership, .turn_off_alerts => 1,
        .confirm_contact => 2,
        .set_choices => 3,
        .set_contact => 15,
        else => unreachable,
    };
    if (count != expected) return error.Malformed;
    for (values[0..count]) |value| if (value == null) return error.Malformed;
    if (values[0].?.len != 8) return error.Malformed;
    const user = std.mem.readInt(i64, values[0].?[0..8], .big);
    if (user <= 0) return error.Malformed;
    self.bound_contact = .{ .user = user };
    if (self.extended == .set_choices) {
        for (values[1..3]) |value| if (value.?.len != 1 or value.?[0] > 1) return error.Malformed;
        self.bound_contact.leadership = values[1].?[0] == 1;
        self.bound_contact.alerts = values[2].?[0] == 1;
    }
    if (self.extended == .confirm_contact) {
        if (values[1].?.len != 32) return error.Malformed;
        @memcpy(&self.bound_contact.hash, values[1].?);
    }
    if (self.extended == .set_contact) {
        const lengths = [_]usize{ 2, 2, 24, 16 };
        for (lengths, values[1..5]) |length, value| if (value.?.len != length) return error.Malformed;
        const ciphertext = values[5].?;
        if (ciphertext.len < 3 or ciphertext.len > contact_address_size_max) return error.Malformed;
        if (values[6].?.len != 32) return error.Malformed;
        var sealed: Users.SealedAddress = .{
            .version = std.mem.readInt(i16, values[1].?[0..2], .big),
            .key_id = std.mem.readInt(i16, values[2].?[0..2], .big),
            .len = @intCast(ciphertext.len),
        };
        @memcpy(&sealed.nonce, values[3].?);
        @memcpy(&sealed.tag, values[4].?);
        @memcpy(sealed.ciphertext[0..ciphertext.len], ciphertext);
        self.bound_contact.sealed = sealed;
        @memcpy(&self.bound_contact.hash, values[6].?);
        // The email's user is the row's.
        if (!std.mem.eql(u8, values[7].?, values[0].?)) return error.Malformed;
        const mail_lengths = [_]usize{ 4, 2, 2, 2, 24, 16 };
        for (mail_lengths, values[8..14]) |length, value| if (value.?.len != length) return error.Malformed;
        self.bound_contact.day_cap = std.mem.readInt(i32, values[8].?[0..4], .big);
        if (self.bound_contact.day_cap < 1) return error.Malformed;
        const mail = values[14].?;
        if (mail.len == 0 or mail.len > mail_message_size_max) return error.Malformed;
        const held = &self.bound_contact.mail;
        held.* = .{
            .kind = std.mem.readInt(i16, values[9].?[0..2], .big),
            .key_id = std.mem.readInt(i16, values[11].?[0..2], .big),
            .len = @intCast(mail.len),
        };
        @memcpy(&held.nonce, values[12].?);
        @memcpy(&held.tag, values[13].?);
        @memcpy(held.ciphertext[0..mail.len], mail);
    }
    assert(self.bound_contact.user == user);
}

/// A contact statement, against the store: refused as a syntax error without one.
pub fn contact(self: anytype, out: *Output) Error!void {
    assert(self.state == .ready);
    const kind = self.extended;
    self.extended = .unknown;
    const bound = self.bound_contact;
    self.bound_contact = .{};
    // A Sync with no Bind of its own: Postgres would refuse the unbound portal.
    if (bound.user == 0) return error.Malformed;
    const store = self.users orelse {
        try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
        return out.ready();
    };
    try out.message('1', "");
    try out.message('2', "");
    const column = "\x00\x00\x00\x00\x00\x00\x00";
    const int2 = "\x00\x00\x00\x15\x00\x02\xff\xff\xff\xff\x00\x01";
    const int8 = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
    const bytea = "\x00\x00\x00\x11\xff\xff\xff\xff\xff\xff\x00\x01";
    const boolean = "\x00\x00\x00\x10\x00\x01\xff\xff\xff\xff\x00\x01";
    const sealed = "v" ++ column ++ int2 ++ "k" ++ column ++ int2 ++ "n" ++ column ++ bytea ++ "t" ++ column ++ bytea ++ "c" ++ column ++ bytea;
    try out.message('T', switch (kind) {
        .read_contact => "\x00\x0e" ++ sealed ++ sealed ++ "e" ++ column ++ int8 ++ "l" ++ column ++ boolean ++
            "d" ++ column ++ boolean ++ "a" ++ column ++ boolean,
        .read_pending => "\x00\x03h" ++ column ++ bytea ++ "n" ++ column ++ bytea ++ "l" ++ column ++ boolean,
        .remove_contact, .set_choices, .turn_off_leadership, .turn_off_alerts => "\x00\x01count" ++ column ++ int8,
        else => "\x00\x01user_id" ++ column ++ int8,
    });
    const refused: ?*const [5]u8 = refused: {
        if (store.contact_refusal) |code| {
            store.contact_refusal = null;
            break :refused code;
        }
        break :refused switch (kind) {
            .read_contact => try readContact(store, bound.user, out),
            .set_contact => try setContact(store, &bound, out),
            .read_pending => try readPending(store, bound.user, out),
            .confirm_contact => try confirmContact(store, &bound, out),
            .remove_contact => try removeContact(store, bound.user, out),
            .set_choices => try setChoices(store, &bound, out),
            .turn_off_leadership => try turnOff(store, bound.user, true, out),
            .turn_off_alerts => try turnOff(store, bound.user, false, out),
            else => unreachable,
        };
    };
    if (refused) |code| {
        try out.begin('E');
        try out.string("SERROR");
        try out.bytes("C");
        try out.string(code);
        try out.bytes("Mrefused\x00\x00");
        out.finish();
    } else try out.message('C', "SELECT 1\x00");
    try out.ready();
    assert(self.extended == .unknown);
}
