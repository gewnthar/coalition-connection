//! Tests for one inventory read (src/esi/inventory_walk.zig): every step in order, and
//! each way a read ends.

const std = @import("std");
const testing = std.testing;
const answer = @import("answer.zig");
const walk_mod = @import("inventory_walk.zig");
const store = @import("inventory_store.zig");

const Walk = walk_mod.Walk;
const lm = "Wed, 23 Dec 2026 12:00:00 GMT";
const lm_other = "Wed, 23 Dec 2026 12:05:00 GMT";
const expires = "Wed, 23 Dec 2026 13:00:00 GMT";
const expires_s: i64 = 1_798_030_800;
const wall: i64 = 1_798_027_300;

const item = "{\"item_id\":1000000000001,\"location_flag\":\"Hangar\",\"is_singleton\":true,\"location_id\":60003760,\"quantity\":1,\"type_id\":587}";
const blueprint = "{\"item_id\":7,\"location_flag\":\"Hangar\",\"location_id\":60003760,\"runs\":-1,\"material_efficiency\":10,\"time_efficiency\":20,\"type_id\":691}";

fn page(status: u16, body: []const u8, pages: ?[]const u8, last_modified: []const u8) answer.Response {
    return .{ .status = status, .body = body, .headers = .{ .pages = pages, .last_modified = last_modified, .expires = expires } };
}

fn begun(walk: *Walk) !void {
    walk.start(90000001, 4, .live);
    const action = walk.next(wall);
    try testing.expect(action.store == .begin);
    action.store.begin.out.* = 3;
    walk.onStored(1);
}

/// Answers the walk's next ask, which must be for `route` page `number`.
fn answerPage(walk: *Walk, route: @import("route.zig").Route, number: u16, response: *const answer.Response) !void {
    const action = walk.next(wall);
    try testing.expectEqual(route, action.ask.route);
    try testing.expectEqual(number, action.ask.page);
    walk.onAnswer(response, wall);
}

/// Answers a new read's first page with `response`, which must stop it for `failure`.
fn expectStopped(walk: *Walk, response: *const answer.Response, failure: store.Failure) !void {
    try begun(walk);
    try answerPage(walk, .assets, 1, response);
    const stop = walk.next(wall).store.stop;
    try testing.expectEqual(failure, stop.failure);
    try testing.expectEqual(@as(i64, 3), stop.read);
    walk.onStored(1);
    try testing.expectEqual(walk_mod.Result.stopped, walk.result);
}

test "inventory walk: assets, blueprints, names and the switch, in order, under one read number" {
    var walk: Walk = .{};
    try begun(&walk);
    const one = page(200, "[" ++ item ++ "]", "2", lm);
    try answerPage(&walk, .assets, 1, &one);
    var action = walk.next(wall);
    try testing.expectEqual(@as(i64, 3), action.store.items.read);
    try testing.expectEqual(@as(usize, 1), action.store.items.rows.len);
    walk.onStored(1);
    const two = page(200, "[]", null, lm);
    try answerPage(&walk, .assets, 2, &two);
    try testing.expectEqual(@as(usize, 0), walk.next(wall).store.items.rows.len);
    walk.onStored(1);
    const prints = page(200, "[" ++ blueprint ++ "]", "1", lm);
    try answerPage(&walk, .blueprints, 1, &prints);
    action = walk.next(wall);
    try testing.expectEqual(@as(i32, -1), action.store.blueprints.rows[0].runs);
    walk.onStored(1);
    action = walk.next(wall);
    try testing.expectEqual(@as(u64, 0), action.store.wanted.after);
    action.store.wanted.out[0] = 1000000000001;
    walk.onStored(1);
    action = walk.next(wall);
    try testing.expectEqual(@as(usize, 1), action.ask.items.len);
    const named: answer.Response = .{ .status = 200, .body = "[{\"item_id\":1000000000001,\"name\":\"Box\"}]", .headers = .{} };
    walk.onAnswer(&named, wall);
    action = walk.next(wall);
    try testing.expectEqualStrings("Box", action.store.names.rows[0].slice());
    walk.onStored(1);
    // A batch short of full is the last: no second wanted round.
    action = walk.next(wall);
    try testing.expectEqual(@as(i64, 3), action.store.switch_read.read);
    try testing.expectEqual(expires_s, action.store.switch_read.expires);
    walk.onStored(1);
    try testing.expect(!walk.running());
    try testing.expectEqual(walk_mod.Result.switched, walk.result);
}

test "inventory walk: a full batch of names asks again past its last item, a failed one is left out" {
    var walk: Walk = .{};
    try begun(&walk);
    const empty = page(200, "[]", "1", lm);
    try answerPage(&walk, .assets, 1, &empty);
    _ = walk.next(wall).store.items;
    walk.onStored(1);
    try answerPage(&walk, .blueprints, 1, &empty);
    _ = walk.next(wall).store.blueprints;
    walk.onStored(1);
    var action = walk.next(wall);
    for (action.store.wanted.out, 0..) |*id, index| id.* = 10 + index;
    walk.onStored(store.wanted_max);
    action = walk.next(wall);
    try testing.expectEqual(store.wanted_max, action.ask.items.len);
    const refused: answer.Response = .{ .status = 403, .body = "", .headers = .{} };
    walk.onAnswer(&refused, wall);
    action = walk.next(wall);
    try testing.expectEqual(@as(u64, 10 + store.wanted_max - 1), action.store.wanted.after);
    // Out of order came from a bad row: the read switches without more names.
    action.store.wanted.out[0] = 5;
    walk.onStored(1);
    try testing.expect(walk.next(wall).store == .switch_read);
}

test "inventory walk: too many pages, or pages that changed, stop the read with a noted failure" {
    var walk: Walk = .{};
    try begun(&walk);
    const many = page(200, "[]", "101", lm);
    try answerPage(&walk, .assets, 1, &many);
    var action = walk.next(wall);
    try testing.expectEqual(store.Failure.too_many_pages, action.store.stop.failure);
    try testing.expectEqual(expires_s, action.store.stop.expires);
    walk.onStored(1);
    try testing.expectEqual(walk_mod.Result.stopped, walk.result);

    try begun(&walk);
    const first = page(200, "[]", "100", lm);
    try answerPage(&walk, .assets, 1, &first);
    _ = walk.next(wall).store.items;
    walk.onStored(1);
    const changed = page(200, "[]", null, lm_other);
    try answerPage(&walk, .assets, 2, &changed);
    action = walk.next(wall);
    try testing.expectEqual(store.Failure.changed, action.store.stop.failure);
    walk.onStored(1);
    try testing.expectEqual(walk_mod.Result.stopped, walk.result);
}

test "inventory walk: a refused page marks the read refused, a failed one ends it, a store that finds nothing is gone" {
    var walk: Walk = .{};
    try begun(&walk);
    const refused = page(403, "", null, lm);
    try answerPage(&walk, .assets, 1, &refused);
    try testing.expect(walk.next(wall).store == .refused);
    walk.onStored(1);
    try testing.expectEqual(walk_mod.Result.refused, walk.result);

    // A failed page, an unreadable one, no answer, or a 401 stop the read, noted as failed.
    const failed = page(503, "", null, lm);
    try expectStopped(&walk, &failed, .failed);
    const bad = page(200, "[{}]", "1", lm);
    try expectStopped(&walk, &bad, .failed);
    const unauthorized = page(401, "", null, lm);
    try expectStopped(&walk, &unauthorized, .failed);
    // A count past even the routes' bound is still too many pages; one that isn't a
    // number is a failed page.
    const huge = page(200, "[]", "600", lm);
    try expectStopped(&walk, &huge, .too_many_pages);
    const junk = page(200, "[]", "6x", lm);
    try expectStopped(&walk, &junk, .failed);
    try begun(&walk);
    _ = walk.next(wall);
    walk.onAnswer(error.DeadlinePassed, wall);
    try testing.expectEqual(store.Failure.failed, walk.next(wall).store.stop.failure);

    try begun(&walk);
    const one = page(200, "[]", "1", lm);
    try answerPage(&walk, .assets, 1, &one);
    _ = walk.next(wall);
    walk.onStored(0);
    try testing.expectEqual(walk_mod.Result.gone, walk.result);

    try begun(&walk);
    try answerPage(&walk, .assets, 1, &one);
    _ = walk.next(wall);
    walk.onStored(null);
    try testing.expectEqual(walk_mod.Result.store_failed, walk.result);

    walk.start(90000001, 4, .live);
    _ = walk.next(wall);
    walk.onStored(0);
    try testing.expectEqual(walk_mod.Result.gone, walk.result);
}

test "inventory walk: an ask the queue refuses ends a page read, but only skips a names batch" {
    var walk: Walk = .{};
    try begun(&walk);
    _ = walk.next(wall);
    walk.onRefusedAsk();
    try testing.expectEqual(store.Failure.failed, walk.next(wall).store.stop.failure);

    try begun(&walk);
    const empty = page(200, "[]", "1", lm);
    try answerPage(&walk, .assets, 1, &empty);
    _ = walk.next(wall).store.items;
    walk.onStored(1);
    try answerPage(&walk, .blueprints, 1, &empty);
    _ = walk.next(wall).store.blueprints;
    walk.onStored(1);
    const action = walk.next(wall);
    action.store.wanted.out[0] = 9;
    walk.onStored(1);
    try testing.expect(walk.next(wall) == .ask);
    walk.onRefusedAsk();
    try testing.expect(walk.next(wall).store == .switch_read);
    // No items to name goes straight to the switch.
    try begun(&walk);
    try answerPage(&walk, .assets, 1, &empty);
    _ = walk.next(wall).store.items;
    walk.onStored(1);
    try answerPage(&walk, .blueprints, 1, &empty);
    _ = walk.next(wall).store.blueprints;
    walk.onStored(1);
    _ = walk.next(wall).store.wanted;
    walk.onStored(0);
    try testing.expect(walk.next(wall).store == .switch_read);
}
