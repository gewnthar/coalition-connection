//! The stand-in's answers to the check-in statements (src/admin/checkin.zig): who on a
//! page of the inactivity list can get one, and one check-in queued, with every check
//! `checkin_admit` and `mail_admit` make, in their order, against the store.

const std = @import("std");
const assert = std.debug.assert;
const stand_in = @import("stand_in.zig");
const stand_in_contact = @import("stand_in_contact.zig");

const Error = stand_in.Error;
const Output = stand_in.Output;
const Users = stand_in.Users;
const bindValues = stand_in.bindValues;
const inactive_rows_max = stand_in.inactive_rows_max;
const mail_message_size_max = stand_in.mail_message_size_max;
const mail_per_user_daily_max = stand_in.mail_per_user_daily_max;

/// Copies of checkin.zig's rules and refusals, since the stand-in builds on its own; its
/// tests check they agree.
pub const checkin_days: i64 = 14;
pub const leader_daily_max: u8 = 100;
pub const refusals = [4]*const [5]u8{ "UI001", "UI002", "UI003", "UI004" };
pub const audit_action = "admin.inactive.checkin";
const day: i64 = 86_400;

/// A check-in statement's Bind values, kept for its Sync.
pub const CheckinBound = struct {
    /// The candidates' read: the moment, the cutoff's seconds, the first row, the person or 0.
    now: i64 = 0,
    seconds: i64 = 0,
    offset: i64 = 0,
    /// The person: the candidates' `$4`, or the one a check-in goes to.
    user: i64 = 0,
    leader: i64 = 0,
    day_cap: i32 = 0,
    mail: Users.SealedMail = .{},
};

/// Keeps a check-in statement's Bind values: four int8 and what counts as seen (an int2,
/// 0 to 2) for the read; for a check-in the queue's eight and the leader.
pub fn bindCheckin(self: anytype, body: []const u8) Error!void {
    var values: [9]?[]const u8 = @splat(null);
    const count = try bindValues(body, &values);
    const read = self.extended == .checkin_candidates;
    if (count != @as(u32, if (read) 5 else 9)) return error.Malformed;
    for (values[0..count]) |value| if (value == null) return error.Malformed;
    assert(read or self.extended == .checkin_queue);
    // Filled in place: the email it holds is too large to copy.
    const bound = &self.bound_checkin;
    bound.* = .{};
    errdefer bound.* = .{};
    if (read) {
        var ints: [4]i64 = undefined;
        for (values[0..4], &ints) |value, *int| int.* = try int8(value.?);
        bound.now = ints[0];
        bound.seconds = ints[1];
        bound.offset = ints[2];
        bound.user = ints[3];
        if (bound.now <= 0 or bound.seconds <= 0 or bound.offset < 0 or bound.user < 0) return error.Malformed;
        // No time in game is recorded here, so every choice of what counts reads the same.
        const seen = values[4].?;
        if (seen.len != 2 or seen[0] != 0 or seen[1] > 2) return error.Malformed;
    } else {
        const lengths = [_]usize{ 4, 2, 2, 2, 24, 16 };
        for (lengths, values[1..7]) |length, value| if (value.?.len != length) return error.Malformed;
        const mail = values[7].?;
        if (mail.len == 0 or mail.len > mail_message_size_max) return error.Malformed;
        bound.user = try int8(values[0].?);
        bound.leader = try int8(values[8].?);
        bound.day_cap = std.mem.readInt(i32, values[1].?[0..4], .big);
        if (bound.user <= 0 or bound.leader <= 0 or bound.day_cap < 1) return error.Malformed;
        bound.mail = .{
            .kind = std.mem.readInt(i16, values[2].?[0..2], .big),
            .key_id = std.mem.readInt(i16, values[4].?[0..2], .big),
            .len = @intCast(mail.len),
        };
        @memcpy(&bound.mail.nonce, values[5].?);
        @memcpy(&bound.mail.tag, values[6].?);
        @memcpy(bound.mail.ciphertext[0..mail.len], mail);
    }
    // Exactly one of the two statements' values is bound.
    assert((bound.now > 0) != (bound.leader > 0));
}

fn int8(bytes: []const u8) Error!i64 {
    comptime assert(@sizeOf(i64) == 8);
    if (bytes.len != 8) return error.Malformed;
    return std.mem.readInt(i64, bytes[0..8], .big);
}

/// A check-in statement, against the store: refused as a syntax error without one.
pub fn checkin(self: anytype, out: *Output) Error!void {
    assert(self.state == .ready);
    const kind = self.extended;
    self.extended = .unknown;
    const bound = &self.bound_checkin;
    defer bound.* = .{};
    // A Sync with no Bind of its own: Postgres would refuse the unbound portal.
    if (bound.now == 0 and bound.leader == 0) return error.Malformed;
    assert(kind == .checkin_candidates or kind == .checkin_queue);
    const store = self.users orelse {
        try out.message('E', "SERROR\x00C42601\x00Msyntax error\x00\x00");
        return out.ready();
    };
    try out.message('1', "");
    try out.message('2', "");
    const column = "\x00\x00\x00\x00\x00\x00\x00";
    const int2 = "\x00\x00\x00\x15\x00\x02\xff\xff\xff\xff\x00\x01";
    const int8_type = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
    const text = "\x00\x00\x00\x19\xff\xff\xff\xff\xff\xff\x00\x01";
    const bytea = "\x00\x00\x00\x11\xff\xff\xff\xff\xff\xff\x00\x01";
    try out.message('T', switch (kind) {
        .checkin_candidates => "\x00\x08i" ++ column ++ int8_type ++ "m" ++ column ++ text ++ "l" ++ column ++ int8_type ++
            "v" ++ column ++ int2 ++ "k" ++ column ++ int2 ++ "n" ++ column ++ bytea ++ "t" ++ column ++ bytea ++ "c" ++ column ++ bytea,
        else => "\x00\x01id" ++ column ++ int8_type,
    });
    const refused: ?*const [5]u8 = switch (kind) {
        .checkin_candidates => try candidates(store, bound, out),
        .checkin_queue => try queue(store, bound, out),
        else => unreachable,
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
}

/// Whether `user` can get a check-in at `now`: a confirmed address with messages from
/// leadership, no leave that hasn't ended, no check-in in the last 14 days; or the
/// refusal `checkin_admit` raises first.
pub fn refusalOf(store: *Users, user: *const Users.User, now: i64) ?*const [5]u8 {
    assert(user.id > 0);
    assert(now > 0);
    const row = store.contactRow(user.id);
    const emailable = if (row) |found| found.leadership and found.confirmed != null else false;
    if (!emailable) return refusals[0];
    if (user.leave_end) |end| if (end > now) return refusals[1];
    if (user.last_checkin) |last| if (last > now - checkin_days * day) return refusals[2];
    return null;
}

/// `Candidates`: the list's page, as `listInactive` picks it, less whoever can't get one.
fn candidates(store: *Users, bound: *const CheckinBound, out: *Output) Error!?*const [5]u8 {
    assert(bound.now > 0 and bound.offset >= 0);
    const cutoff = bound.now - bound.seconds;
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
    const first: u32 = @intCast(@min(bound.offset, count));
    for (picked[first..@min(count, first + inactive_rows_max)]) |row| {
        if (bound.user != 0 and row.id != bound.user) continue;
        if (refusalOf(store, row, bound.now) != null) continue;
        const name = store.characterRowConst(row.main).?.nameSlice();
        try out.begin('D');
        try out.int(i16, 8);
        try out.int(i32, 8);
        try out.int(i64, row.id);
        try out.int(i32, @intCast(name.len));
        try out.bytes(name);
        if (row.last_login) |time| {
            try out.int(i32, 8);
            try out.int(i64, time);
        } else try out.int(i32, -1);
        try stand_in_contact.writeSealed(out, store.contactRow(row.id).?.confirmed);
        out.finish();
    }
    return null;
}

/// `Queue`: `checkin_admit`'s checks and counts, then `mail_admit`'s, then the email
/// queued and the audit entry; the queued row's ID back.
fn queue(store: *Users, bound: *const CheckinBound, out: *Output) Error!?*const [5]u8 {
    assert(bound.user > 0 and bound.leader > 0);
    const now = store.clock;
    assert(now > 0);
    const user = store.userRow(bound.user) orelse return refusals[0];
    if (refusalOf(store, user, now)) |code| return code;
    const leader = store.userRow(bound.leader) orelse return "22023";
    const today = @divFloor(now, day);
    const sent: u8 = if (leader.checkins_day == today) leader.checkins else 0;
    if (sent >= leader_daily_max) return refusals[3];
    const row = store.contactRow(bound.user).?;
    // `mail_admit`: the install's cap over every email queued, then the person's day.
    if (store.contact_mails >= bound.day_cap) return "UM003";
    if (row.mails >= mail_per_user_daily_max) return "UM002";
    leader.checkins = sent + 1;
    leader.checkins_day = today;
    user.last_checkin = now;
    row.mails += 1;
    store.contact_mails += 1;
    store.last_mail = bound.mail;
    store.audits += 1;
    store.audit_actor = bound.leader;
    store.audit_subject = bound.user;
    @memcpy(store.audit_action[0..audit_action.len], audit_action);
    store.audit_action_len = audit_action.len;
    try stand_in.idRow(out, store.contact_mails);
    return null;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// Queues a check-in for `user` from `leader` against `store`: the refusal, or null.
fn testQueue(store: *Users, leader: i64, user: i64) !?*const [5]u8 {
    var bytes: [256]u8 = undefined;
    var out: Output = .{ .buffer = &bytes };
    const bound: CheckinBound = .{ .user = user, .leader = leader, .day_cap = 300, .mail = .{ .kind = 2, .len = 1 } };
    return queue(store, &bound, &out);
}

// Postgres orders two leaders' check-ins by `checkin_admit`'s lock; the stand-in runs one
// statement at a time, so this checks what the second then finds.
test "stand-in check-ins: a second leader after the first finds the check-in, and the refusals come in checkin_admit's order" {
    const store = try testing.allocator.create(Users);
    defer testing.allocator.destroy(store);
    store.* = .{};
    const ann = store.newUser(90000001).?;
    const bob = store.newUser(90000002).?;
    const cee = store.newUser(90000003).?;
    // No address yet: can't be emailed.
    try testing.expectEqualStrings("UI001", (try testQueue(store, ann, cee)).?);
    // Messages from leadership ticked, but no confirmed address; then confirmed, not ticked.
    store.contacts[0] = .{ .user = cee, .pending = .{ .len = 3 }, .leadership = true };
    try testing.expectEqualStrings("UI001", (try testQueue(store, ann, cee)).?);
    store.contacts[0] = .{ .user = cee, .confirmed = .{ .len = 3 } };
    try testing.expectEqualStrings("UI001", (try testQueue(store, ann, cee)).?);
    store.contacts[0] = .{ .user = cee, .confirmed = .{ .len = 3 }, .leadership = true };
    // On leave and checked in lately: the leave is named first.
    store.userRow(cee).?.leave_end = store.clock + 1;
    store.userRow(cee).?.last_checkin = store.clock;
    try testing.expectEqualStrings("UI002", (try testQueue(store, ann, cee)).?);
    store.userRow(cee).?.leave_end = null;
    store.userRow(cee).?.last_checkin = null;
    // Two leaders at once: the first is let through, the second finds it.
    try testing.expectEqual(@as(?*const [5]u8, null), try testQueue(store, ann, cee));
    try testing.expectEqualStrings("UI003", (try testQueue(store, bob, cee)).?);
    try testing.expectEqual(@as(u32, 1), store.contact_mails);
    try testing.expectEqual(@as(u8, 0), store.userRow(bob).?.checkins);
    // Fourteen days on, another can go; a leader at the day's cap can't send it.
    store.clock += checkin_days * day;
    store.userRow(bob).?.checkins = leader_daily_max;
    store.userRow(bob).?.checkins_day = @divFloor(store.clock, day);
    try testing.expectEqualStrings("UI004", (try testQueue(store, bob, cee)).?);
    try testing.expectEqual(@as(?*const [5]u8, null), try testQueue(store, ann, cee));
    try testing.expectEqual(@as(u8, 1), store.userRow(ann).?.checkins);
    // The mail queue's own caps, after checkin_admit's: the person's day, then the site's.
    store.clock += checkin_days * day;
    store.contacts[0].mails = mail_per_user_daily_max;
    try testing.expectEqualStrings("UM002", (try testQueue(store, ann, cee)).?);
    store.contacts[0].mails = 0;
    store.contact_mails = 300;
    try testing.expectEqualStrings("UM003", (try testQueue(store, ann, cee)).?);
    try testing.expectEqual(@as(u8, 1), store.userRow(ann).?.checkins);
}
