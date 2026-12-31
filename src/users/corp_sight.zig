//! Who may see a corporation's stored lists (roadmap core 90): one rule, shared by the
//! contracts and projects pages, written the way the alerts already judge it.
//!
//! Job:
//!   A person sees a corporation's contracts or projects only through a character of
//!   theirs in that corporation now, whose token holds the list's scope, whose person
//!   ticked the list's feature, and whose own read of the corporation's route was not
//!   refused by EVE. It is the same as the alerts' rule (src/alerts/contracts_watch.zig):
//!   a watch exists only while the token holds the scope and the tick stands
//!   (src/alerts/watch.zig), it names the character's corporation now, and a read EVE
//!   refused shows nothing. A character that left the corporation sees nothing of it,
//!   though the list stays while another member may see it.
//!
//! Inputs: the person's parameter, the feature, scope and route, all at compile time.
//! Outputs: a statement fragment naming the corporations, one row each.
//! Limits: one row per character of the person, at most characters_per_user_max, each
//! read through its key.

const std = @import("std");
const assert = std.debug.assert;
const contracts_store = @import("../esi/contracts_store.zig");
const projects_store = @import("../esi/projects_store.zig");

/// A SELECT of the corporations person `person` (a parameter such as "$1") may see the
/// lists of, by feature `feature`, scope `scope` and route `route`: column corporation_id.
pub fn corporationsSql(comptime person: []const u8, comptime feature: u8, comptime scope: u64, comptime route: u8) []const u8 {
    comptime assert(person.len >= 2 and person[0] == '$');
    comptime assert(scope != 0 and route > 0);
    return std.fmt.comptimePrint("SELECT DISTINCT sc.corporation_id FROM characters sc " ++
        "JOIN esi_tokens st ON st.character_id = sc.character_id " ++
        "JOIN user_features sf ON sf.user_id = sc.user_id AND sf.feature = {[feature]d} " ++
        "WHERE sc.user_id = {[person]s} AND sc.corporation_id IS NOT NULL AND st.scopes & {[scope]d} = {[scope]d} " ++
        "AND NOT EXISTS (SELECT 1 FROM esi_reads sr WHERE sr.route = {[route]d} AND sr.subject = sc.character_id " ++
        "AND sr.page = 0 AND sr.refused_at IS NOT NULL)", .{ .person = person, .feature = feature, .scope = scope, .route = route });
}

/// The corporations whose contracts person $1 may see.
pub const contracts_sql = corporationsSql("$1", contracts_store.feature_id, contracts_store.corporation_scope, contracts_store.corporation_route);
/// The corporations whose projects person $1 may see.
pub const projects_sql = corporationsSql("$1", projects_store.feature_id, projects_store.scope, projects_store.route_number);

const testing = std.testing;

test "corp sight: a corporation is seen only through a member now with the scope, the tick and an unrefused read" {
    inline for (.{ contracts_sql, projects_sql }) |text| {
        try testing.expect(std.mem.find(u8, text, "WHERE sc.user_id = $1 AND sc.corporation_id IS NOT NULL") != null);
        try testing.expect(std.mem.find(u8, text, "sr.subject = sc.character_id AND sr.page = 0 AND sr.refused_at IS NOT NULL") != null);
    }
    try testing.expect(std.mem.find(u8, contracts_sql, "sf.feature = 5 ") != null);
    try testing.expect(std.mem.find(u8, contracts_sql, "sr.route = 18 ") != null);
    try testing.expect(std.mem.find(u8, projects_sql, "sr.route = 19 ") != null);
    const scope = std.fmt.comptimePrint("st.scopes & {d} = {d}", .{ projects_store.scope, projects_store.scope });
    try testing.expect(std.mem.find(u8, projects_sql, scope) != null);
}
