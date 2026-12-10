//! Startup-trip cases for receives and cancels, on both real I/O types and the simulator
//! alike, plus the connection table's counts called straight. sim/startup_trip.zig runs
//! them with the rest; see that file for how a run's exit code is read. A pass shows that
//! some assertion fired during the armed call, not which one, so each case is set up so
//! that only the checks it names can fire, and the mutations listed with the change show
//! which case each check needs.
//!
//! Submission stops. The table stops a second receive or a second cancel in flight on one
//! connection, and a send or a receive after its cancel, through `Table.assertRoomFor`,
//! which both I/O types call before they check the queue. Each trip case first puts in the
//! one operation its call meets: a receive on the entry in use (the peer), or a cancel on
//! another entry in use (the stop entry), still in flight or, for `_done`, completed. A
//! plain case can also be stopped behind `assertRoomFor`, by the matching assertion in
//! `receiveSubmitted`, `sendSubmitted` or `cancelSubmitted`, or by `operationSubmitted`'s
//! count check. Its `_queue_full` twin fills every other slot first (sends in the share a
//! send may take, cancels in the cancels' share, the accept in its slot), so without
//! `assertRoomFor` the call returns QueueFull: only that check can stop it. The two
//! `_queue_full` controls make the same fill and show that a receive or a cancel the
//! contract allows does meet QueueFull. On the real type every entry holds the same socket,
//! so the fill's cancels also end the first receive in the kernel; nothing polls before the
//! call, so the table still counts it.
//!
//! Count cases. Through an I/O type the count assertions in `receiveSubmitted`,
//! `sendSubmitted` and `cancelSubmitted` are never the only check left, so the `table_`
//! count cases call them straight on one entry in use, where nothing else can fire.
//!
//! Completion stops. A send or a receive that completes Canceled on a connection nobody
//! cancelled stands for a Canceled the table never asked for, which the I/O types stop on
//! through `Table.assertCanceled`. On the real type, the harness cancels the operation's
//! kernel request itself, by the user data the type gave it, so the completion that comes
//! back is ECANCELED on an entry the table never cancelled. On the simulator, which never
//! ends one Canceled without a cancel, the harness forges the drawn outcome instead. The
//! poll is the call, and only `assertCanceled` can stop it. On the simulator, a receive
//! buffer the caller writes into while the receive is in flight stops the poll too, on the
//! operation's byte hash.
//!
//! The epoll type runs every real case on the real type's table, through the same helpers.
//! Its fills are the real type's, since it keeps the same shares. Its operations wait in
//! its own queue, not the kernel's, so for a Canceled nobody asked for the harness moves
//! the first operation from the queue to the finished list, ended Canceled, as an epoll
//! type that ended it without a cancel would; the poll then hands it back, and only
//! `assertCanceled` can stop it.
//!
//! Controls make the sequences the contract allows and check what comes back: a receive
//! gets the client's bytes (on the simulator, into a buffer that held the poison while in
//! flight); a second receive after the first completed gets the next ones; a cancel with a
//! receive or a send in flight reaches it, and it completes Canceled; a second cancel after
//! the first completed goes in.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const cc = @import("coalition_connection");
const trip = @import("startup_trip_cases.zig");
const harness = @import("startup_trip.zig");

const connections = harness.connections;
const Entry = harness.Entry;
const Real = harness.Real;
const Epoll = harness.Epoll;
const Sim = harness.Sim;
const StopCall = trip.StopCall;
const CountCall = trip.CountCall;

/// The id of the operation a case puts in first, and of the call itself: past every id a
/// fill hands out (`send_peer_id` is one past the last), so neither meets the distinct-id
/// check.
const pre_id: cc.io.OperationId = harness.send_peer_id + 1;
const call_id: cc.io.OperationId = harness.send_peer_id + 2;

/// A receive's buffer: shorter than the simulated client's bytes, so a second receive has
/// more to read.
const receive_buffer_len: u32 = 16;
/// What a real control's far end writes for its first and second receive: different
/// bytes, so a second receive that reads nothing or the same bytes again shows.
const real_first_bytes = "startup_trip rcv";
const real_second_bytes = "second receive!!";
/// What every simulated client sends, at most `receive_buffer_len` bytes a receive.
const sim_client_bytes = "startup_trip simulated client 32";
/// What the harness clears a receive buffer to before a control's receive, and what it
/// writes into one in flight: neither is the simulator's poison nor any client byte.
const buffer_cleared: u8 = 0;
const buffer_written: u8 = 'z';

/// The simulator's seed. The cancel controls need their receive or send not yet due when
/// the cancel goes in, which the seed's first delay decides; each control checks the
/// outcome, so a seed that draws a delay of 0 fails that control, never passes a trip case.
const sim_stop_seed: u64 = 0x5eed;

/// Writes `drainPeerSendBuffer` makes from the local end, `blocking_write_bytes` each,
/// before the socketpair's buffer is full: far more than its default size.
const blocking_writes_max: u32 = 4096;
const blocking_write_bytes: u32 = 4096;

comptime {
    assert(real_first_bytes.len == receive_buffer_len);
    assert(real_second_bytes.len == receive_buffer_len);
    assert(!std.mem.eql(u8, real_first_bytes, real_second_bytes));
    assert(sim_client_bytes.len > receive_buffer_len);
    assert(sim_client_bytes.len <= cc.io.sim.client_stream_bytes_max);
    assert(receive_buffer_len <= cc.constants.http_request_size_max);
    assert(buffer_written != cc.io.sim.receive_poison);
    assert(buffer_cleared != cc.io.sim.receive_poison);
    for (real_first_bytes ++ real_second_bytes ++ sim_client_bytes) |byte| {
        assert(byte != buffer_cleared and byte != buffer_written);
    }
}

/// The operation a case puts in first, if any.
const Pre = enum { none, receive_on_peer, send_on_peer, cancel_on_stop };

fn callPre(call: StopCall) Pre {
    const pre: Pre = switch (call) {
        .receive_second,
        .receive_second_queue_full,
        .receive_canceled_unasked,
        .receive_written_in_flight,
        .receive_after_receive,
        .cancel_receive,
        => .receive_on_peer,
        .send_canceled_unasked, .cancel_send => .send_on_peer,
        .send_after_cancel,
        .send_after_cancel_queue_full,
        .receive_after_cancel,
        .receive_after_cancel_queue_full,
        .send_after_cancel_done,
        .send_after_cancel_done_queue_full,
        .receive_after_cancel_done,
        .receive_after_cancel_done_queue_full,
        .cancel_second,
        .cancel_second_queue_full,
        .cancel_after_cancel,
        => .cancel_on_stop,
        .receive_peer, .receive_queue_full, .cancel_queue_full => .none,
    };
    // The fill-only controls and the plain receive put nothing in first; every trip case
    // does.
    assert(pre != .none or callAllowed(call));
    assert(pre == .none or !(callAllowed(call) and callFills(call)));
    return pre;
}

/// Whether the case completes its first operation before its call.
fn callDrainsPre(call: StopCall) bool {
    const drains = switch (call) {
        .receive_after_receive,
        .cancel_after_cancel,
        .send_after_cancel_done,
        .send_after_cancel_done_queue_full,
        .receive_after_cancel_done,
        .receive_after_cancel_done_queue_full,
        => true,
        else => false,
    };
    // Only a receive or a cancel is drained first; a send in first is the one the call
    // meets in flight.
    const pre = callPre(call);
    assert(!drains or pre == .receive_on_peer or pre == .cancel_on_stop);
    assert(!drains or call != .cancel_receive);
    return drains;
}

/// Whether the case fills every other slot of the queue before its call.
fn callFills(call: StopCall) bool {
    const fills = switch (call) {
        .receive_second_queue_full,
        .send_after_cancel_queue_full,
        .receive_after_cancel_queue_full,
        .send_after_cancel_done_queue_full,
        .receive_after_cancel_done_queue_full,
        .cancel_second_queue_full,
        .receive_queue_full,
        .cancel_queue_full,
        => true,
        else => false,
    };
    // The completion cases make a poll, which no fill changes.
    assert(!fills or callIsPoll(call) == false);
    assert(!fills or call != .cancel_send);
    return fills;
}

/// Whether the case's call is a poll, not a submission: the completion cases. A list of
/// its own; `callFills` and `callAllowed` check it against theirs.
fn callIsPoll(call: StopCall) bool {
    const poll = switch (call) {
        .receive_canceled_unasked, .send_canceled_unasked, .receive_written_in_flight => true,
        else => false,
    };
    // Each poll case completes an operation it puts in first, never a cancel.
    assert(!poll or call != .cancel_after_cancel);
    assert(!poll or call != .receive_peer);
    return poll;
}

/// Whether the contract allows `call`: the controls. The cases file says the same through
/// each case's outcome, and sim/startup_trip.zig checks the two agree at compile time.
pub fn callAllowed(call: StopCall) bool {
    const allowed = switch (call) {
        .receive_peer,
        .receive_after_receive,
        .cancel_receive,
        .cancel_send,
        .cancel_after_cancel,
        .receive_queue_full,
        .cancel_queue_full,
        => true,
        else => false,
    };
    // A control submits; only its fill ones fill.
    assert(!allowed or !callIsPoll(call));
    const fill_control = call == .receive_queue_full or call == .cancel_queue_full;
    assert(!allowed or !callFills(call) or fill_control);
    return allowed;
}

/// What the case's call is: a submission, or (for the completion cases) a poll.
const Call = union(enum) { submit: cc.io.Operation, poll };

/// The two entries a case names, by id: both handed out under generation 0 and never
/// released, so each id is its index.
const Ids = struct { peer: cc.io.PeerId, stop: cc.io.PeerId };

const real_ids: Ids = .{ .peer = trip.real_peer_id, .stop = trip.real_cancel_first };
const sim_ids: Ids = .{ .peer = trip.sim_peer_index, .stop = trip.sim_cancel_first };

comptime {
    assert(real_ids.peer != real_ids.stop and sim_ids.peer != sim_ids.stop);
    // The fill cancels the stop entry and the `cancels_fill - 1` entries after it.
    assert(real_ids.stop + trip.cancels_fill <= trip.real_table_size);
    assert(sim_ids.stop + trip.cancels_fill <= trip.sim_table_size);
    assert(call_id > pre_id and pre_id > harness.send_peer_id);
}

/// The case's call, on its I/O type's two entries.
fn callFor(call: StopCall, ids: Ids, buffer: []u8) Call {
    assert(ids.peer != ids.stop);
    assert(buffer.len == receive_buffer_len);
    const send_bytes = harness.sim_send_bytes;
    return switch (call) {
        .receive_second,
        .receive_second_queue_full,
        .receive_peer,
        .receive_after_receive,
        .receive_queue_full,
        => .{ .submit = .{ .receive = .{ .peer = ids.peer, .buffer = buffer } } },
        .send_after_cancel,
        .send_after_cancel_queue_full,
        .send_after_cancel_done,
        .send_after_cancel_done_queue_full,
        => .{ .submit = .{ .send = .{ .peer = ids.stop, .bytes = send_bytes } } },
        .receive_after_cancel,
        .receive_after_cancel_queue_full,
        .receive_after_cancel_done,
        .receive_after_cancel_done_queue_full,
        => .{ .submit = .{ .receive = .{ .peer = ids.stop, .buffer = buffer } } },
        .cancel_second, .cancel_second_queue_full, .cancel_after_cancel => .{
            .submit = .{ .cancel = .{ .peer = ids.stop } },
        },
        .cancel_receive, .cancel_send, .cancel_queue_full => .{
            .submit = .{ .cancel = .{ .peer = ids.peer } },
        },
        .receive_canceled_unasked, .send_canceled_unasked, .receive_written_in_flight => .poll,
    };
}

/// The operation the case puts in first, if any.
fn preOperation(call: StopCall, ids: Ids, buffer: []u8) ?cc.io.Operation {
    assert(ids.peer != ids.stop);
    assert(buffer.len == receive_buffer_len);
    return switch (callPre(call)) {
        .none => null,
        .receive_on_peer => .{ .receive = .{ .peer = ids.peer, .buffer = buffer } },
        .send_on_peer => .{ .send = .{ .peer = ids.peer, .bytes = harness.sim_send_bytes } },
        .cancel_on_stop => .{ .cancel = .{ .peer = ids.stop } },
    };
}

/// The I/O types the stop cases run on.
fn assertTarget(comptime T: type) void {
    assert(T == *Real or T == *Epoll or T == *Sim);
}

/// How a submission was answered.
const Refusal = enum { none, queue_full, slots_kept_for_accepts, cancels_full, accept_too_soon };

fn submitOn(target: anytype, id: cc.io.OperationId, operation: cc.io.Operation) Refusal {
    comptime assertTarget(@TypeOf(target));
    const submitted_before = target.submitted;
    target.submit(.{ .id = id, .operation = operation }) catch |err| {
        // A refusal takes nothing.
        assert(target.submitted == submitted_before);
        return switch (err) {
            error.QueueFull => .queue_full,
            error.SlotsKeptForAccepts => .slots_kept_for_accepts,
            error.CancelsFull => .cancels_full,
            error.AcceptTooSoon => .accept_too_soon,
        };
    };
    assert(target.submitted == submitted_before + 1);
    return .none;
}

fn inFlightOn(target: anytype) u32 {
    comptime assertTarget(@TypeOf(target));
    const in_flight: u32 = if (@TypeOf(target) == *Sim) target.in_flight else target.inFlight();
    assert(in_flight <= harness.slots_max);
    return in_flight;
}

/// Polls `target` until `completions` is full or the drain gives up; returns how many came.
fn drainOn(target: anytype, completions: []cc.io.Completion) u32 {
    comptime assertTarget(@TypeOf(target));
    assert(!harness.armed);
    const count = if (@TypeOf(target) == *Sim)
        harness.drainSim(target, completions)
    else
        harness.drain(target, completions);
    assert(count <= completions.len);
    return count;
}

/// Submits a setup operation, which must go in.
fn submitSetup(
    target: anytype,
    case: trip.Case,
    id: cc.io.OperationId,
    operation: cc.io.Operation,
) void {
    assert(!harness.armed);
    const in_flight_before = inFlightOn(target);
    if (submitOn(target, id, operation) != .none) {
        harness.setupFailed(case, "a setup operation was refused");
    }
    assert(inFlightOn(target) == in_flight_before + 1);
}

/// Drains one completion, which must carry `id`, and returns its result.
fn drainOne(target: anytype, case: trip.Case, id: cc.io.OperationId) cc.io.Result {
    assert(!harness.armed);
    assert(inFlightOn(target) > 0);
    var completions: [1]cc.io.Completion = undefined;
    if (drainOn(target, &completions) != 1) {
        harness.setupFailed(case, "an operation never completed");
    }
    if (completions[0].id != id) harness.setupFailed(case, "a completion under another id");
    return completions[0].result;
}

/// Puts the case's first operation in, and completes it for the cases that call after a
/// finished one. Returns the bytes a first receive read, 0 for any other case.
fn putPre(target: anytype, case: trip.Case, call: StopCall, ids: Ids, buffer: []u8) u32 {
    assert(!harness.armed);
    assert(inFlightOn(target) == 0);
    const operation = preOperation(call, ids, buffer) orelse return 0;
    submitSetup(target, case, pre_id, operation);
    if (!callDrainsPre(call)) return 0;
    var read: u32 = 0;
    switch (drainOne(target, case, pre_id)) {
        .receive => |received| {
            read = received catch harness.setupFailed(case, "the first receive failed");
            if (read == 0) harness.setupFailed(case, "the first receive read nothing");
        },
        .cancel => |reached| if (reached != 0) {
            harness.setupFailed(case, "the first cancel reached an operation");
        },
        .send, .execute, .accept, .connect => {
            harness.setupFailed(case, "the first operation came back as another kind");
        },
    }
    assert(inFlightOn(target) == 0);
    return read;
}

/// Fills every slot of `target`'s queue the case's first operation left, all but the
/// accept's: a one-byte send to the peer in each slot of the share a send may take, and a
/// cancel in each of the cancels' slots, of the stop entry and the entries after it. A
/// first cancel still in flight holds the stop entry's slot already; one completed leaves
/// it to the peer instead, so the stop entry has no cancel in flight at the call.
fn fillAround(target: anytype, case: trip.Case, call: StopCall, ids: Ids) void {
    assert(!harness.armed);
    assert(callFills(call));
    const pre = callPre(call);
    const pre_in_flight = pre != .none and !callDrainsPre(call);
    const receive_in_flight = pre_in_flight and pre == .receive_on_peer;
    const sends: u32 = harness.send_slots_max - @intFromBool(receive_in_flight);
    var id: cc.io.OperationId = harness.first_fill_id;
    var filled: u32 = 0;
    while (filled < sends) : (filled += 1) {
        const send: cc.io.Send = .{ .peer = ids.peer, .bytes = &.{harness.fill_byte} };
        submitSetup(target, case, id, .{ .send = send });
        id += 1;
    }
    var cancel: u32 = @intFromBool(pre == .cancel_on_stop);
    if (pre == .cancel_on_stop and !pre_in_flight) {
        submitSetup(target, case, id, .{ .cancel = .{ .peer = ids.peer } });
        id += 1;
    }
    while (cancel < trip.cancels_fill) : (cancel += 1) {
        submitSetup(target, case, id, .{ .cancel = .{ .peer = ids.stop + cancel } });
        id += 1;
    }
    // One slot is left, the accept's.
    if (inFlightOn(target) != harness.slots_max - 1) {
        harness.setupFailed(case, "the fill missed a slot");
    }
    assert(id <= harness.slots_max);
}

/// What a control's call must leave as it was or change only as it says.
const Before = struct {
    peer: Entry,
    stop: Entry,
    in_flight: u32,
    submitted: u64,
};

fn before(target: anytype, table: *const connections.Table, ids: Ids) Before {
    assert(!harness.armed);
    assert(table.lookup(ids.peer) != null and table.lookup(ids.stop) != null);
    return .{
        .peer = table.get(ids.peer).*,
        .stop = table.get(ids.stop).*,
        .in_flight = inFlightOn(target),
        .submitted = target.submitted,
    };
}

/// The checks every case's setup ends with: what the call meets is in place.
fn assertSetup(table: *const connections.Table, call: StopCall, ids: Ids) void {
    assert(!harness.armed);
    const pre = callPre(call);
    const in_flight = pre != .none and !callDrainsPre(call);
    const peer = table.get(ids.peer);
    const stop = table.get(ids.stop);
    if (in_flight and pre == .receive_on_peer) assert(peer.receiving);
    if (in_flight and pre == .send_on_peer) assert(peer.sends_in_flight == 1);
    if (pre == .cancel_on_stop) assert(stop.canceled and stop.cancel_in_flight == in_flight);
    // Only a fill around a completed cancel cancels the peer.
    assert(peer.canceled == (callFills(call) and pre == .cancel_on_stop and !in_flight));
}

fn notTripped(case: trip.Case) noreturn {
    assert(!harness.armed);
    assert(case.trips);
    const message = "startup_trip: {s} returned without tripping: the check is missing\n";
    std.debug.print(message, .{case.name});
    std.process.exit(harness.exit_not_tripped);
}

fn controlFailed(case: trip.Case, comptime what: []const u8) noreturn {
    assert(!harness.armed);
    assert(!case.trips);
    std.debug.print("startup_trip: {s} control failed: " ++ what ++ "\n", .{case.name});
    std.process.exit(harness.exit_control_failed);
}

/// Makes the case's one call; nothing else runs while `armed` is set.
fn callOn(target: anytype, call: StopCall, ids: Ids, buffer: []u8) Refusal {
    assert(harness.armed);
    assert(harness.child_calls == harness.child_calls_armed);
    switch (callFor(call, ids, buffer)) {
        .submit => |operation| return submitOn(target, call_id, operation),
        .poll => {
            var completions: [1]cc.io.Completion = undefined;
            _ = target.poll(&completions);
            return .none;
        },
    }
}

/// What a receive control must read: `bytes[0..count]` with `count` at least `count_min`.
const Expected = struct { bytes: []const u8, count_min: u32 };

/// Checks a control's call did what the contract says, then drains what it put in.
fn control(
    target: anytype,
    table: *const connections.Table,
    held: *const Before,
    call: StopCall,
    case: trip.Case,
    refusal: Refusal,
    expected: Expected,
    buffer: []const u8,
) void {
    assert(callAllowed(call));
    assert(!harness.armed);
    if (harness.child_calls != harness.child_calls_armed) {
        controlFailed(case, "the call reached an allocator");
    }
    if (callFills(call)) {
        if (refusal != .queue_full) controlFailed(case, "a full queue took the call");
        const same = inFlightOn(target) == held.in_flight and target.submitted == held.submitted and
            std.meta.eql(table.get(idsOf(target).peer).*, held.peer) and
            std.meta.eql(table.get(idsOf(target).stop).*, held.stop);
        if (!same) controlFailed(case, "a refused call changed the queue or an entry");
        return;
    }
    if (refusal != .none) controlFailed(case, "the call was refused");
    if (inFlightOn(target) != held.in_flight + 1) controlFailed(case, "the call was not counted");
    switch (call) {
        .receive_peer, .receive_after_receive => {
            receiveControl(target, table, case, expected, buffer);
        },
        .cancel_receive, .cancel_send => {
            var completions: [2]cc.io.Completion = undefined;
            if (drainOn(target, &completions) != 2) {
                controlFailed(case, "an operation never completed");
            }
            if (!cancelHeld(&completions)) {
                controlFailed(case, "the cancel did not end the operation Canceled");
            }
            const entry = table.get(idsOf(target).peer);
            const idle = !entry.receiving and entry.sends_in_flight == 0 and
                !entry.cancel_in_flight;
            if (!entry.canceled or !idle) controlFailed(case, "the entry's counts are wrong");
        },
        .cancel_after_cancel => {
            if (!table.get(idsOf(target).stop).cancel_in_flight) {
                controlFailed(case, "the cancel was not counted");
            }
            const result = drainOne(target, case, call_id);
            if (result.cancel != 0) controlFailed(case, "the second cancel reached an operation");
            if (table.get(idsOf(target).stop).cancel_in_flight) {
                controlFailed(case, "the cancel stayed counted");
            }
        },
        else => unreachable, // Asserted allowed above; the fill controls returned.
    }
    if (inFlightOn(target) != 0) controlFailed(case, "operations are left in flight");
}

fn idsOf(target: anytype) Ids {
    comptime assertTarget(@TypeOf(target));
    // The epoll type runs on the real type's table.
    const chosen = if (@TypeOf(target) == *Sim) sim_ids else real_ids;
    assert(chosen.peer != chosen.stop);
    return chosen;
}

/// A receive control's receive is counted, then completes with the client's next bytes,
/// and is uncounted. On the simulator the buffer holds the poison until the completion.
fn receiveControl(
    target: anytype,
    table: *const connections.Table,
    case: trip.Case,
    expected: Expected,
    buffer: []const u8,
) void {
    assert(expected.count_min > 0 and expected.count_min <= expected.bytes.len);
    assert(buffer.len == receive_buffer_len);
    const peer = idsOf(target).peer;
    if (!table.get(peer).receiving) controlFailed(case, "the receive was not counted");
    if (@TypeOf(target) == *Sim and !std.mem.allEqual(u8, buffer, cc.io.sim.receive_poison)) {
        controlFailed(case, "the buffer in flight does not hold the poison");
    }
    const result = drainOne(target, case, call_id);
    const got = result.receive catch controlFailed(case, "the receive failed");
    if (got < expected.count_min or got > expected.bytes.len or got > buffer.len) {
        controlFailed(case, "the receive read the wrong count");
    }
    if (!std.mem.eql(u8, buffer[0..got], expected.bytes[0..got])) {
        controlFailed(case, "the receive read other bytes");
    }
    if (table.get(peer).receiving) controlFailed(case, "the receive stayed counted");
}

/// The first operation (`pre_id`, a receive or a send) completed Canceled and the cancel
/// (`call_id`) reached exactly it, in either order.
fn cancelHeld(completions: []const cc.io.Completion) bool {
    assert(completions.len == 2);
    assert(completions[0].id != completions[1].id);
    var ended_canceled = false;
    var reached_one = false;
    for (completions) |completion| switch (completion.result) {
        .receive => |received| {
            if (completion.id != pre_id) return false;
            if (received) |_| return false else |err| ended_canceled = err == error.Canceled;
        },
        .send => |sent| {
            if (completion.id != pre_id) return false;
            if (sent) |_| return false else |err| ended_canceled = err == error.Canceled;
        },
        .cancel => |reached| {
            if (completion.id != call_id) return false;
            reached_one = reached == 1;
        },
        .execute, .accept, .connect => return false,
    };
    return ended_canceled and reached_one;
}

// The real I/O type.

/// Builds the real cases' table and ring as `runRealCase` does, sets up what the case
/// needs, and makes its call.
pub fn runReal(startup: *cc.StartupAllocator, call: StopCall, case: trip.Case) noreturn {
    assert(startup.phase == .startup);
    assert(call != .receive_written_in_flight); // The cases file never names it here.
    const pair = harness.socketPair(case);
    var table = harness.realTable(startup, case, pair[0]);
    var real = Real.init(startup, &table, linux.geteuid()) catch |err| {
        const message = "startup_trip: {s} setup failed: no io_uring ring ({t})\n";
        std.debug.print(message, .{ case.name, err });
        std.process.exit(harness.exit_setup_failed);
    };
    startup.finishStartup();
    table.assertInvariants();
    var buffer: [receive_buffer_len]u8 = @splat(buffer_cleared);

    const first_read = setupReal(&real, &table, call, case, pair, &buffer);
    const held = before(&real, &table, real_ids);
    harness.child_calls_armed = harness.child_calls;
    harness.armed = true;
    const refusal = callOn(&real, call, real_ids, &buffer);
    harness.armed = false;

    if (case.trips) notTripped(case);
    assert(first_read == 0 or call == .receive_after_receive);
    const bytes = if (call == .receive_after_receive) real_second_bytes else real_first_bytes;
    const expected: Expected = .{ .bytes = bytes, .count_min = bytes.len };
    control(&real, &table, &held, call, case, refusal, expected, &buffer);
    std.process.exit(trip.exit_finished);
}

/// Sets up what a real case's call meets. Returns what a first receive read.
fn setupReal(
    real: anytype,
    table: *const connections.Table,
    call: StopCall,
    case: trip.Case,
    pair: [2]linux.fd_t,
    buffer: *[receive_buffer_len]u8,
) u32 {
    comptime assert(@TypeOf(real) == *Real or @TypeOf(real) == *Epoll);
    assert(!harness.armed);
    assert(real.inFlight() == 0);
    // The far end writes what each receive control's receive reads before it goes in.
    const receives_first = call == .receive_peer or call == .receive_after_receive;
    if (receives_first) writeFarEnd(pair[1], real_first_bytes, case);
    // A send the call meets in flight must wait: the local end's buffer is full first.
    if (callPre(call) == .send_on_peer) fillSendBuffer(pair[0], case);
    const read = putPre(real, case, call, real_ids, buffer);
    if (call == .receive_after_receive) {
        if (read != real_first_bytes.len) harness.setupFailed(case, "the first receive read short");
        writeFarEnd(pair[1], real_second_bytes, case);
    }
    if (callFills(call)) {
        fillAround(real, case, call, real_ids);
        _ = harness.fillAccept(real, case);
        if (real.free_count != 0) harness.setupFailed(case, "the fill left a slot free");
    }
    const unasked = call == .receive_canceled_unasked or call == .send_canceled_unasked;
    if (unasked) {
        if (@TypeOf(real) == *Real) {
            cancelInKernel(real, case, if (call == .receive_canceled_unasked) .receive else .send);
        } else {
            forgeCanceledEpoll(real, case);
        }
    }
    @memset(buffer, buffer_cleared);
    assertSetup(table, call, real_ids);
    return read;
}

/// Cancels the first operation's kernel request, by the user data the real type gave it,
/// asking for no completion of the cancel itself on success, so the real type never sees
/// an id it didn't hand out. Waits until the operation's completion, ECANCELED, is the only
/// one on the ring, unread, so the armed poll reads it.
fn cancelInKernel(real: *Real, case: trip.Case, kind: cc.io.Kind) void {
    assert(!harness.armed);
    assert(real.inFlight() == 1);
    var index: u32 = 0;
    var found: ?u32 = null;
    while (index < real.slots.len) : (index += 1) {
        const slot = &real.slots[index];
        if (slot.in_use and slot.kind == kind and slot.id == pre_id) found = index;
    }
    assert(index == real.slots.len);
    const target = found orelse harness.setupFailed(case, "found no slot holding the operation");
    // Past every slot index, so a cancel that failed shows as a completion nobody owns.
    const cancel_tag: u64 = std.math.maxInt(u64);
    const sqe = real.ring.cancel(cancel_tag, target, 0) catch {
        harness.setupFailed(case, "no submission entry");
    };
    sqe.flags |= linux.IOSQE_CQE_SKIP_SUCCESS;
    _ = real.ring.submit_and_wait(1) catch harness.setupFailed(case, "could not enter the ring");
    if (real.ring.cq_ready() != 1) harness.setupFailed(case, "found other completions on the ring");
    const cqe = real.ring.cq.cqes[real.ring.cq.head.* & real.ring.cq.mask];
    if (cqe.user_data != target) {
        harness.setupFailed(case, "the kernel cancel did not end the operation");
    }
    const canceled = -@as(i32, @backingInt(linux.E.CANCELED));
    if (cqe.res != canceled) harness.setupFailed(case, "the operation did not end ECANCELED");
}

fn writeFarEnd(remote: linux.fd_t, bytes: []const u8, case: trip.Case) void {
    assert(!harness.armed);
    assert(bytes.len == receive_buffer_len);
    const rc = linux.write(remote, bytes.ptr, bytes.len);
    if (linux.errno(rc) != .SUCCESS or rc != bytes.len) {
        harness.setupFailed(case, "could not write the far end");
    }
}

/// Writes from the local end, without waiting, until its buffer is full, so the next send
/// on it waits in the kernel until a cancel ends it. The far end is never read.
fn fillSendBuffer(local: linux.fd_t, case: trip.Case) void {
    assert(!harness.armed);
    assert(local >= 0);
    var chunk: [blocking_write_bytes]u8 = @splat(harness.fill_byte);
    var writes: u32 = 0;
    while (writes < blocking_writes_max) : (writes += 1) {
        const rc = linux.sendto(local, &chunk, chunk.len, linux.MSG.DONTWAIT, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN => return,
            else => harness.setupFailed(case, "could not fill the local end's buffer"),
        }
    }
    harness.setupFailed(case, "the local end's buffer never filled");
}

// The epoll type.

/// The epoll type, set up in place: it is large, so it lives in static memory, as in the
/// server. Each case runs in its own process, so one is enough.
var epoll_storage: Epoll = undefined;

/// Builds the real cases' table, sets the epoll type up on it, sets up what the case needs
/// as `setupReal` does, and makes its call.
pub fn runEpoll(startup: *cc.StartupAllocator, call: StopCall, case: trip.Case) noreturn {
    assert(startup.phase == .startup);
    assert(call != .receive_written_in_flight); // The cases file never names it here.
    const pair = harness.socketPair(case);
    var table = harness.realTable(startup, case, pair[0]);
    const epoll = &epoll_storage;
    epoll.init(startup, &table, linux.geteuid()) catch |err| {
        const message = "startup_trip: {s} setup failed: no epoll instance ({t})\n";
        std.debug.print(message, .{ case.name, err });
        std.process.exit(harness.exit_setup_failed);
    };
    startup.finishStartup();
    table.assertInvariants();
    var buffer: [receive_buffer_len]u8 = @splat(buffer_cleared);

    const first_read = setupReal(epoll, &table, call, case, pair, &buffer);
    const held = before(epoll, &table, real_ids);
    harness.child_calls_armed = harness.child_calls;
    harness.armed = true;
    const refusal = callOn(epoll, call, real_ids, &buffer);
    harness.armed = false;

    if (case.trips) notTripped(case);
    assert(first_read == 0 or call == .receive_after_receive);
    const bytes = if (call == .receive_after_receive) real_second_bytes else real_first_bytes;
    const expected: Expected = .{ .bytes = bytes, .count_min = bytes.len };
    control(epoll, &table, &held, call, case, refusal, expected, &buffer);
    std.process.exit(trip.exit_finished);
}

/// Moves the first operation, queued and not yet tried, to the epoll type's finished list,
/// ended Canceled though nobody cancelled its connection.
fn forgeCanceledEpoll(epoll: *Epoll, case: trip.Case) void {
    assert(!harness.armed);
    assert(epoll.inFlight() == 1);
    if (epoll.retry.count != 1 or epoll.done.count != 0) {
        harness.setupFailed(case, "the first operation is not alone in the queue");
    }
    const index = epoll.retry.items[epoll.retry.head];
    assert(index < epoll.slots.len);
    const slot = &epoll.slots[index];
    if (slot.id != pre_id) harness.setupFailed(case, "found no slot holding the operation");
    slot.result = switch (slot.operation) {
        .send => .{ .send = error.Canceled },
        .receive => .{ .receive = error.Canceled },
        .execute, .accept, .cancel, .connect => {
            harness.setupFailed(case, "the first operation is no send or receive");
        },
    };
    slot.state = .done;
    epoll.retry.head = (epoll.retry.head + 1) % @as(u32, @intCast(epoll.slots.len));
    epoll.retry.count = 0;
    epoll.done.items[epoll.done.head] = index;
    epoll.done.count = 1;
    assert(epoll.inFlight() == 1);
}

// The simulator.

/// Builds the simulator cases' table as `runSimCase` does, attaches it, gives every client
/// the same bytes, sets up what the case needs, and makes its call.
pub fn runSim(startup: *cc.StartupAllocator, call: StopCall, case: trip.Case) noreturn {
    assert(startup.phase == .startup);
    var table = harness.simTable(startup, case);
    startup.finishStartup();
    table.assertInvariants();
    var sim = Sim.init(sim_stop_seed, 0);
    sim.attachTable(&table);
    sim.setClientStream(sim_client_bytes, receive_buffer_len);
    var buffer: [receive_buffer_len]u8 = @splat(buffer_cleared);

    const first_read = setupSim(&sim, &table, call, case, &buffer);
    const held = before(&sim, &table, sim_ids);
    harness.child_calls_armed = harness.child_calls;
    harness.armed = true;
    const refusal = callOn(&sim, call, sim_ids, &buffer);
    harness.armed = false;

    if (case.trips) notTripped(case);
    // A second receive reads on from where the first stopped.
    assert(first_read == 0 or call == .receive_after_receive);
    const expected: Expected = .{ .bytes = sim_client_bytes[first_read..], .count_min = 1 };
    control(&sim, &table, &held, call, case, refusal, expected, &buffer);
    std.process.exit(trip.exit_finished);
}

/// Sets up what a simulator case's call meets. Returns what a first receive read.
fn setupSim(
    sim: *Sim,
    table: *const connections.Table,
    call: StopCall,
    case: trip.Case,
    buffer: *[receive_buffer_len]u8,
) u32 {
    assert(!harness.armed);
    assert(sim.in_flight == 0);
    const read = putPre(sim, case, call, sim_ids, buffer);
    if (read > receive_buffer_len) {
        harness.setupFailed(case, "the first receive read past its buffer");
    }
    if (callFills(call)) {
        fillAround(sim, case, call, sim_ids);
        const accept: cc.io.Accept = .{ .listener = harness.fill_listener };
        submitSetup(sim, case, harness.slots_max, .{ .accept = accept });
    }
    const unasked = call == .receive_canceled_unasked or call == .send_canceled_unasked;
    if (unasked) forgeCanceled(sim, case);
    if (call == .receive_written_in_flight) {
        // The caller writes into the buffer the simulator holds, then waits for it.
        buffer[0] = buffer_written;
        tickPastDelays(sim);
    }
    // A buffer the call hands over is cleared first; one in flight keeps what it holds.
    if (callPre(call) != .receive_on_peer or callDrainsPre(call)) @memset(buffer, buffer_cleared);
    assertSetup(table, call, sim_ids);
    return read;
}

/// Makes the first operation complete Canceled though nobody cancelled its connection, as
/// a simulator that ended it without a cancel would, then waits until it is due.
fn forgeCanceled(sim: *Sim, case: trip.Case) void {
    assert(!harness.armed);
    assert(sim.in_flight == 1);
    var index: u32 = 0;
    var forged: u32 = 0;
    while (index < sim.slots.len) : (index += 1) {
        if (sim.slots[index]) |*slot| {
            if (slot.submission.id != pre_id) continue;
            slot.drawn = switch (slot.submission.operation) {
                .send => .{ .send = error.Canceled },
                .receive => .{ .receive = error.Canceled },
                .execute, .accept, .cancel, .connect => {
                    harness.setupFailed(case, "the first operation is no send or receive");
                },
            };
            slot.by_cancel = true;
            forged += 1;
        }
    }
    assert(index == sim.slots.len);
    if (forged != 1) harness.setupFailed(case, "found no slot holding the operation");
    tickPastDelays(sim);
}

fn tickPastDelays(sim: *Sim) void {
    assert(!harness.armed);
    const ticks_before = sim.ticks;
    var ticks: u32 = 0;
    while (ticks <= cc.constants.sim_completion_delay_ticks_max) : (ticks += 1) sim.tick();
    assert(sim.ticks == ticks_before + cc.constants.sim_completion_delay_ticks_max + 1);
}

// The table's counts, called straight.

/// Whether the table allows `call`: the controls.
pub fn countAllowed(call: CountCall) bool {
    const allowed = call == .receive_after_receive or call == .cancel_after_cancel;
    assert(allowed or call == .receive_second or call == .send_after_cancel or
        call == .receive_after_cancel or call == .cancel_second);
    assert(!allowed or call != .send_after_cancel);
    return allowed;
}

/// Builds the simulator cases' table, counts the first operation on the entry in use by
/// hand, and makes the call: the second count. Nothing else runs between them.
pub fn runCount(startup: *cc.StartupAllocator, call: CountCall, case: trip.Case) noreturn {
    assert(startup.phase == .startup);
    var table = harness.simTable(startup, case);
    startup.finishStartup();
    table.assertInvariants();
    const peer = sim_ids.peer;
    switch (call) {
        .receive_second => table.receiveSubmitted(peer),
        .receive_after_receive => {
            table.receiveSubmitted(peer);
            table.receiveCompleted(peer);
        },
        .send_after_cancel, .receive_after_cancel, .cancel_second => table.cancelSubmitted(peer),
        .cancel_after_cancel => {
            table.cancelSubmitted(peer);
            table.cancelCompleted(peer);
        },
    }
    const entry_before = table.get(peer).*;
    // A trip case's first count is still in flight; a control's has completed.
    const first_in_flight = entry_before.receiving or entry_before.cancel_in_flight;
    assert(first_in_flight != countAllowed(call));
    harness.child_calls_armed = harness.child_calls;
    harness.armed = true;
    switch (call) {
        .receive_second,
        .receive_after_cancel,
        .receive_after_receive,
        => table.receiveSubmitted(peer),
        .send_after_cancel => table.sendSubmitted(peer),
        .cancel_second, .cancel_after_cancel => table.cancelSubmitted(peer),
    }
    harness.armed = false;
    if (case.trips) notTripped(case);
    // The control's second count took, and nothing else in the entry changed.
    var expected = entry_before;
    if (call == .receive_after_receive) {
        expected.receiving = true;
    } else {
        expected.cancel_in_flight = true;
    }
    if (!std.meta.eql(table.get(peer).*, expected)) {
        controlFailed(case, "the count left the entry wrong");
    }
    if (harness.child_calls != harness.child_calls_armed) {
        controlFailed(case, "the call reached an allocator");
    }
    std.process.exit(trip.exit_finished);
}
