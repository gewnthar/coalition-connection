//! Conversions between UTC and a zone's local time.
//!
//! Job:
//!   `localType` gives the offset in effect at a UTC second. `toUtc` turns a local time
//!   (seconds since 1970-01-01 as read on the zone's wall clocks) into UTC, saying when
//!   the local time happens twice (clocks set back) or never (clocks set forward).
//!
//! Inputs:
//!   A parsed `Zone` and a time from `civil.time_min` to `civil.time_max`; `toUtc` takes
//!   local times from `window` (26 hours) inside either end.
//!
//! Outputs:
//!   Before a zone's first transition its first local time type applies, after its last
//!   transition its footer rule does, and from the first to the last the transition table
//!   does (RFC 8536). Times outside the accepted range are refused by name.

const std = @import("std");
const assert = std.debug.assert;
const civil = @import("civil.zig");
const posix = @import("posix.zig");
const tzif = @import("tzif.zig");

const LocalType = tzif.LocalType;
const Zone = tzif.Zone;

/// The widest offset a zone may have, so a local time's UTC lies within this of it.
const window: i64 = @max(-@as(i64, tzif.utoff_min), tzif.utoff_max) + 1;
/// Changes one local time's window may hold. Real zones have at most two; more is refused.
const window_changes_max: u32 = 16;
/// Years of rule changes `ruleType` looks back over: each year's two changes fall within
/// a week of that year, so the year before last always has one before any second. It
/// also looks a year ahead, since next year's first change may fall late this year.
const rule_years_back: i32 = 2;

pub const Error = error{
    TimeOutOfRange,
    /// More changes than `window_changes_max` in the 52 hours around a local time.
    WindowChangesTooMany,
};

pub const Local = union(enum) {
    /// The local time happens once.
    unique: i64,
    /// Clocks were set back over it, so it happens twice.
    repeated: struct { earlier: i64, later: i64 },
    /// Clocks were set forward over it, so it never happens. `change` is the UTC second
    /// of that change, the first second after the gap.
    skipped: struct { change: i64 },
};

/// The local time type in effect at UTC second `time`.
pub fn localType(zone: *const Zone, time: i64) Error!LocalType {
    if (time < civil.time_min or time > civil.time_max) return error.TimeOutOfRange;
    assert(zone.type_count >= 1 and zone.type_count <= tzif.types_max);
    assert(zone.transition_count <= tzif.transitions_max);
    const count = zone.transition_count;
    if (count == 0) {
        if (zone.rule) |rule| return ruleType(rule, time);
        return zone.types[0];
    }
    const last = zone.transitions[count - 1];
    if (time > last) {
        if (zone.rule) |rule| return ruleType(rule, time);
    }
    if (time >= last) return zone.types[zone.transition_types[count - 1]];
    if (time < zone.transitions[0]) return zone.types[0];
    return zone.types[zone.transition_types[lastAtOrBefore(zone, time)]];
}

/// The index of the last transition at or before `time`, which lies within the table.
fn lastAtOrBefore(zone: *const Zone, time: i64) u32 {
    assert(zone.transition_count >= 2);
    assert(time >= zone.transitions[0] and time < zone.transitions[zone.transition_count - 1]);
    var low: u32 = 0;
    var high: u32 = zone.transition_count - 1;
    // Invariant: transitions[low] <= time < transitions[high]. Each round halves the gap,
    // so a table of 256 needs at most 8 rounds.
    var rounds: u32 = 0;
    while (high - low > 1) : (rounds += 1) {
        assert(rounds < 32);
        const middle = low + (high - low) / 2;
        if (zone.transitions[middle] <= time) low = middle else high = middle;
    }
    assert(zone.transitions[low] <= time and time < zone.transitions[low + 1]);
    return low;
}

/// The type `rule` puts in effect at `time`.
fn ruleType(rule: posix.Rule, time: i64) LocalType {
    assert(time >= civil.time_min and time <= civil.time_max);
    if (rule.dst == null) return .{ .utoff = rule.std_utoff, .is_dst = false };
    const year = civil.yearOf(time);
    var best: ?posix.Change = null;
    var y: i32 = year - rule_years_back;
    while (y <= year + 1) : (y += 1) {
        for (posix.changesInYear(rule, y)) |change| {
            if (change.at > time) continue;
            if (best == null or change.at > best.?.at) best = change;
        }
    }
    assert(best != null);
    assert(best.?.utoff == rule.std_utoff or best.?.utoff == rule.dst.?.utoff);
    return .{ .utoff = best.?.utoff, .is_dst = best.?.is_dst };
}

const Changes = struct {
    items: [window_changes_max]posix.Change,
    count: u32,

    fn add(self: *Changes, change: posix.Change) Error!void {
        assert(self.count <= window_changes_max);
        if (self.count == window_changes_max) return error.WindowChangesTooMany;
        assert(self.count == 0 or self.items[self.count - 1].at < change.at);
        self.items[self.count] = change;
        self.count += 1;
    }
};

/// Every change in (`low`, `high`], in time order: the table's, then the rule's after it.
fn changesBetween(zone: *const Zone, low: i64, high: i64, changes: *Changes) Error!void {
    assert(low < high);
    assert(changes.count == 0);
    const count = zone.transition_count;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const at = zone.transitions[index];
        if (at <= low or at > high) continue;
        const local_type = zone.types[zone.transition_types[index]];
        try changes.add(.{ .at = at, .utoff = local_type.utoff, .is_dst = local_type.is_dst });
    }
    const rule = zone.rule orelse return;
    var after: i64 = low;
    if (count > 0) {
        const last = zone.transitions[count - 1];
        after = @max(low, last);
        // The rule takes over the second after the last transition. Where it disagrees
        // with the table's last type there, that second is a change of its own.
        const from_table = zone.types[zone.transition_types[count - 1]];
        if (last + 1 > low and last + 1 <= high) {
            const from_rule = ruleType(rule, last + 1);
            if (!std.meta.eql(from_table, from_rule)) {
                try changes.add(.{ .at = last + 1, .utoff = from_rule.utoff, .is_dst = from_rule.is_dst });
                after = last + 1;
            }
        }
    }
    if (rule.dst == null) return;
    // A change may fall up to a week outside its own year, so take the years either side.
    var rule_changes: [8]posix.Change = undefined;
    var rule_count: u32 = 0;
    var year: i32 = civil.yearOf(low) - 1;
    const year_last: i32 = civil.yearOf(high) + 1;
    while (year <= year_last) : (year += 1) {
        assert(rule_count + 2 <= rule_changes.len);
        const pair = posix.changesInYear(rule, year);
        rule_changes[rule_count] = pair[0];
        rule_changes[rule_count + 1] = pair[1];
        rule_count += 2;
    }
    std.sort.insertion(posix.Change, rule_changes[0..rule_count], {}, changeBefore);
    var last: i64 = after;
    for (rule_changes[0..rule_count]) |change| {
        if (change.at <= last or change.at > high) continue;
        try changes.add(change);
        last = change.at;
    }
}

fn changeBefore(_: void, a: posix.Change, b: posix.Change) bool {
    assert(a.utoff >= tzif.utoff_min and a.utoff <= tzif.utoff_max);
    assert(b.utoff >= tzif.utoff_min and b.utoff <= tzif.utoff_max);
    return a.at < b.at;
}

/// The UTC second (or seconds) the zone's wall clocks read as `local`.
pub fn toUtc(zone: *const Zone, local: i64) Error!Local {
    if (local < civil.time_min + window or local > civil.time_max - window) return error.TimeOutOfRange;
    const low = local - window;
    const high = local + window;
    var changes: Changes = .{ .items = undefined, .count = 0 };
    try changesBetween(zone, low, high, &changes);
    var current = try localType(zone, low);
    var start: i64 = low;
    var found: [window_changes_max + 1]i64 = undefined;
    var found_count: u32 = 0;
    var gap: ?i64 = null;
    var index: u32 = 0;
    // Each span [start, end) has one offset; the local time is in it when local - utoff is.
    while (index <= changes.count) : (index += 1) {
        const end: i64 = if (index < changes.count) changes.items[index].at else high + 1;
        const candidate = local - current.utoff;
        if (candidate >= start and candidate < end) {
            found[found_count] = candidate;
            found_count += 1;
        }
        if (index == changes.count) break;
        const next = changes.items[index];
        if (gap == null and candidate >= next.at and local - next.utoff < next.at) gap = next.at;
        current = .{ .utoff = next.utoff, .is_dst = next.is_dst };
        start = next.at;
    }
    assert(found_count <= changes.count + 1);
    if (found_count == 0) {
        assert(gap != null);
        return .{ .skipped = .{ .change = gap.? } };
    }
    if (found_count == 1) return .{ .unique = found[0] };
    assert(found[0] < found[found_count - 1]);
    return .{ .repeated = .{ .earlier = found[0], .later = found[found_count - 1] } };
}
