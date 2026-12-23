//! A pilot's email choices (roadmap core 66, second part): which topics they want email
//! about, at their confirmed contact address.
//!
//! Job:
//!   Own migration 13. `contact_addresses` gains two choices, both off at first: messages
//!   from leadership, and alerts. `mail_queue` gains the topic a message is about (0 for
//!   none, src/mail/unsubscribe.zig's `Topic` otherwise), which the queue's claim and
//!   expiry judge against the choice, so a message is dropped unsent once its choice is off.
//!
//!   `SetChoices` saves both choices from the account page, only while an address is
//!   confirmed. `TurnOff` turns one topic off, for an unsubscribe link, with no login. Each
//!   writes "contact.choice" in the audit log for each choice it changed, with the topic and
//!   on or off as its detail, never the address, in the same statement. Removing the address
//!   (contact.zig's `Remove`) turns both off.
//!
//! Inputs:
//!   The user and their choices; rows read back by the contact job (contact.zig).
//!
//! Outputs:
//!   The migration and each statement's text.

const std = @import("std");
const assert = std.debug.assert;
const query = @import("../pg/query.zig");
const Topic = @import("../mail/unsubscribe.zig").Topic;

/// The column that holds a topic's choice.
pub fn column(topic: Topic) []const u8 {
    const name: []const u8 = switch (topic) {
        .leadership => "leadership",
        .alerts => "alerts",
    };
    assert(name.len > 0 and name.len <= "leadership".len);
    assert(std.mem.eql(u8, name, @tagName(topic)));
    return name;
}

/// Migration 13: the two choices, and each queued message's topic.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE contact_addresses ADD COLUMN leadership bool NOT NULL DEFAULT false,
    \\    ADD COLUMN alerts bool NOT NULL DEFAULT false;
    \\ALTER TABLE mail_queue ADD COLUMN topic int2 NOT NULL DEFAULT 0 CHECK (topic BETWEEN 0 AND {d})
, .{std.enums.values(Topic).len});

/// One audit entry per choice that `before` and `after` (two CTEs returning user_id and
/// both choices) disagree on, with the topic and "on" or "off" as its detail.
fn changesLogged(comptime before: []const u8, comptime after: []const u8) []const u8 {
    comptime assert(before.len > 0 and after.len > 0);
    comptime assert(!std.mem.eql(u8, before, after));
    return "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT a.user_id, 'contact.choice', a.user_id, t.topic || CASE WHEN t.now THEN ' on' ELSE ' off' END " ++
        "FROM " ++ before ++ " b JOIN " ++ after ++ " a ON a.user_id = b.user_id CROSS JOIN LATERAL " ++
        "(VALUES ('leadership', b.leadership, a.leadership), ('alerts', b.alerts, a.alerts)) AS t (topic, was, now) " ++
        "WHERE t.was <> t.now)";
}

/// Saves user `$1`'s choices: leadership `$2`, alerts `$3`, only while they have a
/// confirmed address, with an audit entry for each that changed. Returns how many rows it
/// saved: 1, or 0 with no confirmed address.
pub const SetChoices = query.Statement(
    "WITH before AS (SELECT user_id, leadership, alerts FROM contact_addresses " ++
        "WHERE user_id = $1 AND confirmed_version IS NOT NULL FOR UPDATE), " ++
        "chosen AS (UPDATE contact_addresses c SET leadership = $2, alerts = $3 FROM before b " ++
        "WHERE c.user_id = b.user_id RETURNING c.user_id, c.leadership, c.alerts), " ++
        changesLogged("before", "chosen") ++ " SELECT count(*) FROM chosen",
    &.{ .int8, .bool, .bool },
    &.{.int8},
);

/// Turns `topic` off for user `$1`, whatever else holds, with its audit entry when it was
/// on. Returns how many rows it changed: 1, or 0 when it was already off or there is no row.
pub fn TurnOff(comptime topic: Topic) type {
    const name = comptime column(topic);
    return query.Statement(
        "WITH before AS (SELECT user_id, leadership, alerts FROM contact_addresses " ++
            "WHERE user_id = $1 AND " ++ name ++ " FOR UPDATE), " ++
            "turned AS (UPDATE contact_addresses c SET " ++ name ++ " = false FROM before b " ++
            "WHERE c.user_id = b.user_id RETURNING c.user_id, c.leadership, c.alerts), " ++
            changesLogged("before", "turned") ++ " SELECT count(*) FROM turned",
        &.{.int8},
        &.{.int8},
    );
}

/// What `Remove` adds to its SET: both choices off.
pub const both_off = "leadership = false, alerts = false";

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "contact choices: the migration adds both choices off and the queue's topic" {
    try testing.expect(std.mem.find(u8, schema_sql, "leadership bool NOT NULL DEFAULT false") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "alerts bool NOT NULL DEFAULT false") != null);
    try testing.expect(std.mem.endsWith(u8, schema_sql, "CHECK (topic BETWEEN 0 AND 2)"));
}

test "contact choices: each statement logs only what changed, never an address" {
    for ([_][]const u8{ SetChoices.text, TurnOff(.leadership).text, TurnOff(.alerts).text }) |text| {
        try testing.expect(std.mem.find(u8, text, "WHERE t.was <> t.now") != null);
        try testing.expect(std.mem.find(u8, text, "ciphertext") == null);
    }
    try testing.expect(std.mem.find(u8, SetChoices.text, "confirmed_version IS NOT NULL") != null);
    try testing.expect(std.mem.find(u8, TurnOff(.alerts).text, "SET alerts = false") != null);
    try testing.expect(std.mem.find(u8, TurnOff(.leadership).text, "WHERE user_id = $1 AND leadership FOR UPDATE") != null);
    try testing.expect(std.mem.find(u8, TurnOff(.alerts).text, "leadership = false") == null);
}
