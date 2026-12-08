//! The startup-trip cases: one list, read by build.zig (one run per case, naming the case
//! as its argument) and by sim/startup_trip.zig (what each case does), so the two can't
//! drift apart.
//!
//! Each case names its target and makes one call on it. A `StartupAllocator` case puts the
//! allocator in a phase first; a connection-table case builds a small table with one free
//! entry and the rest in use, then ends startup; a real-I/O case builds a two-entry table
//! whose entry in use holds one end of a socketpair, sets up the real I/O type on it (except
//! for the case that sets it up too late), then ends startup; a simulator case builds a
//! three-entry table with one entry in use, one taken again under a new generation and one
//! free, ends startup, then attaches the table to a simulator; a response-writer case ends
//! startup, then writes one response into a buffer cut from the middle of a larger array,
//! with the body, a header name or a header value placed inside the buffer, across one of
//! its edges, right next to it, or elsewhere; an in-place case ends startup, then writes
//! one in-place response whose body offset or length sits inside, at or one past a bound;
//! a state-machine case ends startup, then asks the connection state machine for one
//! pair's transition; a receive-and-cancel case runs on the real type's or the simulator's
//! setup above, and a table-count case on the simulator's table (sim/startup_trip_stops.zig).
//! A case that `trips` must stop the process on an assertion (before the child allocator is
//! touched, for the allocator), or, for a submitted execute, on the real type's placeholder
//! panic, or, for a pair the state machine doesn't list, on its own panic; a control case
//! makes a call its target allows and must finish normally.

const std = @import("std");
const assert = std.debug.assert;

/// The allocator's phase when the call is made. Mirrors `StartupAllocator.Phase`.
pub const Phase = enum(u8) { startup, running, shutdown };

pub const AllocatorCall = enum(u8) {
    alloc,
    /// 16 bytes to 32.
    resize_grow,
    /// 16 bytes to 8: a shrink must not slip past the guard either.
    resize_shrink,
    /// 16 bytes to 0, which std.mem.Allocator may turn into a free; either way it must trip.
    resize_zero,
    remap_grow,
    remap_shrink,
    free,
    /// Frees 32 bytes when only 16 are live.
    free_oversize,
    /// Asks for the allocator interface again.
    get_allocator,
    finish_startup,
    begin_shutdown,
};

/// A call on the connection table the harness builds: `table_size` entries, `free_id`
/// released again, `writing_id` moved to writing, and the others in use and idle.
pub const TableCall = enum(u8) {
    // release, get and setState(.writing) on the free entry, named under its current
    // generation (the id the next acquire would hand out), so the generation check passes.
    // Its socket field is -1, but the state check comes first.
    release_free,
    get_free,
    set_state_free,
    // The same, after the harness writes a valid-looking socket into the free entry, as a
    // stale field would. The state check alone must stop these.
    release_free_stale_socket,
    get_free_stale_socket,
    // setState(.free) on an entry in use: only release may free an entry.
    set_state_to_free,
    // An id one past the table's last entry, which must trip on the id check, not on an
    // out-of-bounds index.
    release_out_of_range,
    get_out_of_range,
    set_state_out_of_range,
    // lookup, which completions use, returns null for a stale id, but an index past the
    // table is still a bug and must trip on the id check.
    lookup_out_of_range,
    // lookup on the largest index a PeerId can carry, far past the table: the index field's
    // whole range must still meet the id check, not an out-of-bounds read.
    lookup_index_max,
    // The same three calls through a stale id for the idle entry: its index is in use,
    // but the id carries another generation, as an id kept past its connection's release
    // would. The generation check alone must stop these.
    release_stale,
    get_stale,
    set_state_stale,
    // get through the idle entry's live id with only the generation's top bit flipped:
    // a check that compared fewer than all 48 bits would let it through.
    get_stale_top_bit,
    // sendCompleted, which a completion calls: through the idle entry's stale id and
    // through the free entry, each with a send counted on the entry by hand so only the
    // id checks can stop it; and through the idle entry's live id with no send counted.
    send_completed_stale,
    send_completed_free,
    send_completed_uncounted,
    // setState on an entry in use to a state no event of the state machine moves it to,
    // with the head scan empty, so only the check against `connection_state.moves` can stop
    // it: the writing entry to reading_head (a response half sent, read as a new head); the
    // idle entry moved to reading_head first, then back to idle (a half-read head dropped
    // without a response); the idle entry moved to closing first, then to writing (a
    // closing connection brought back).
    set_state_writing_to_head,
    set_state_head_to_idle,
    set_state_closing_to_writing,
    // Controls with the same setup: reading_head to reading_body, and closing to closing,
    // so a trip above is the move check's, not the setup's.
    set_state_head_to_body,
    set_state_closing_to_closing,
    // release on an entry in use that isn't closing: the state machine frees an entry only
    // from closing, so a release from idle or writing skipped it. The state check alone must
    // stop these.
    release_idle,
    release_writing,
    // The same on the idle entry with a send counted by hand, so release would refuse it as
    // busy: the state check must come first, since a release from idle is a bug whatever
    // is in flight, not a refusal to try again.
    release_idle_busy,
    // Controls on the idle entry: get, and a move to writing.
    get_idle,
    set_state_to_writing,
    // Controls on the writing entry, whose socket is 0, the lowest valid descriptor: get, a
    // move back to idle, as after a response on a connection kept open, and release once it
    // is moved to closing first, as the machine frees an entry.
    get_writing,
    set_state_to_idle,
    release_closing,
};

/// A call on the real I/O type (`cc.io.real.Real`), set up on a table of
/// `real_table_size` entries: `real_peer_id` in use, holding one end of a socketpair, and
/// `real_free_id` released again.
pub const RealCall = enum(u8) {
    /// `now` after the type's last reading is set to maxInt(u64): the next reading is
    /// below it, which the clock check must stop.
    now_after_max,
    /// A submitted execute, which the real type refuses with its placeholder panic.
    submit_execute,
    /// A send naming the free entry under its current generation, so the generation check
    /// passes and the table's state check stops it.
    send_free,
    /// The same after the harness writes the socketpair's live descriptor back into the
    /// free entry, as a stale field would hold it: only the table's state check can stop
    /// it, and without that check the send would really go out.
    send_free_stale_socket,
    /// A send naming an id one past the table's last entry: the id check must stop it, not
    /// an out-of-bounds index.
    send_out_of_range,
    /// A send naming the free entry, with the stale descriptor written back as above and
    /// every slot a send may take in use: the peer is checked before the sends' share, so
    /// the call trips instead of returning SlotsKeptForAccepts.
    send_free_slots_full,
    /// The same with an accept in the slot kept for accepts as well, so the whole ring is
    /// in use: the peer is checked before the queue, so the call trips instead of
    /// returning QueueFull.
    send_free_queue_full,
    /// A send to the entry in use whose id is the first fill send's, still in flight, with
    /// every slot a send may take in use: the distinct-id check comes before the sends'
    /// share, so the call trips instead of returning SlotsKeptForAccepts. Of the two refusals only
    /// SlotsKeptForAccepts applies here, so this also fails if the check runs only on a full ring.
    send_duplicate_id_slots_full,
    /// The same with an accept in the slot kept for accepts as well, so the whole ring is
    /// in use: both refusals apply, so the call trips only if the distinct-id check comes
    /// before both, instead of returning QueueFull.
    send_duplicate_id_queue_full,
    /// `Real.init` after startup has finished.
    init_running,
    /// A second accept while the first still waits on its listener, with the ring
    /// otherwise empty: accepts in flight would pass `accepts_in_flight_max`, so the call
    /// trips. The share's own count trips it too when the accept is taken, so this case
    /// pins neither check alone; the queue-full case below pins the early one.
    accept_second,
    /// The same with every slot a send may take in use too, so the ring is full: the accept
    /// limit is checked before the queue, so the call trips instead of returning QueueFull.
    accept_second_queue_full,
    // Controls.
    /// `now` on a fresh type: a reading at or after the last, which becomes the last.
    now_fresh,
    /// A send to the entry in use: completes with its byte count, and the far end of the
    /// socketpair reads the same bytes.
    send_peer,
    /// A send to the entry in use with every slot a send may take in use: SlotsKeptForAccepts,
    /// and nothing changes.
    send_slots_full,
};

/// A send through the simulator (`cc.io.sim.Sim`) with a table of `sim_table_size`
/// entries attached: `sim_peer_index` in use, `sim_reused_index` released once and taken
/// again (so the id it was first handed out under is stale), and `sim_free_index` released
/// once. The simulator must refuse each send the real type refuses, through the same table
/// checks, so code that sends on a dead id fails in simulation too.
pub const SimCall = enum(u8) {
    /// A send naming the reused entry under the id it first had: the entry is in use, but
    /// under the next generation, so only the generation check can stop it.
    send_stale,
    /// A send naming the free entry under its current generation (the id the next acquire
    /// would hand out), so the generation check passes and only the state check stops it.
    send_free,
    /// A send naming an id one past the table's last entry, far below the simulator's own
    /// limit on indices: only the table's index check can stop it.
    send_out_of_range,
    /// The stale send with every slot in use: the peer is checked before the queue, as on
    /// the real type, so the call trips instead of returning QueueFull.
    send_stale_queue_full,
    /// A send to the entry in use on a simulator with no table attached: a send that
    /// skipped the table would skip every check above, so the simulator must refuse it.
    send_no_table,
    /// A send to the entry in use whose id is already in flight, with every slot in use:
    /// the distinct-id check comes before the queue, as on the real type, so the call trips
    /// instead of returning QueueFull.
    send_duplicate_id_queue_full,
    /// The same with only the slots a send may take in use: the distinct-id check comes
    /// before the sends' share, as on the real type, so the call trips instead of returning
    /// SlotsKeptForAccepts, and a check run only on a full queue fails it.
    send_duplicate_id_slots_full,
    /// A poll that completes a send whose entry was released while it was in flight (the
    /// harness clears the entry's count first, so the release goes through): the
    /// completion must stop on the table's live-id check, not uncount a dead entry quietly.
    complete_released,
    /// A second accept while the first is still in flight, with nothing else in flight:
    /// accepts in flight would pass `accepts_in_flight_max`, so the call trips, through the
    /// same check as on the real type.
    accept_second,
    /// The same with every slot in use (a send in each slot a send may take, the first
    /// accept in the slot kept back): the accept limit is checked before the queue, as on
    /// the real type, so the call trips instead of returning QueueFull.
    accept_second_queue_full,
    // Controls.
    /// A send to the entry in use: counted on the entry, which then refuses to release,
    /// and uncounted when it completes with every byte sent.
    send_peer,
    /// A send to the entry in use with every slot in use: QueueFull, and nothing changes.
    send_queue_full,
};

/// A receive or a cancel the caller must never make, or a completion it must never get,
/// tried on the real I/O type and on the simulator alike, with the same tables as the
/// `RealCall` and `SimCall` cases. Each trip case first puts in the one operation its call
/// meets (a receive or a send on the entry in use, or a cancel on the stop entry, still in
/// flight or, for `_done`, completed), then makes its call. A `_queue_full` twin also fills
/// every other slot, so the stop must come before the queue's QueueFull. The controls make
/// the calls the contract allows. sim/startup_trip_stops.zig says what each proves.
pub const StopCall = enum(u8) {
    /// A receive while one is already in flight on the same connection.
    receive_second,
    receive_second_queue_full,
    /// A send, or a receive, while a cancel of the connection is in flight.
    send_after_cancel,
    send_after_cancel_queue_full,
    receive_after_cancel,
    receive_after_cancel_queue_full,
    /// A send, or a receive, after a cancel of the connection has completed: the entry
    /// stays cancelled until it is released.
    send_after_cancel_done,
    send_after_cancel_done_queue_full,
    receive_after_cancel_done,
    receive_after_cancel_done_queue_full,
    /// A cancel while one is already in flight on the same connection.
    cancel_second,
    cancel_second_queue_full,
    /// A receive, or a send, that completes Canceled on a connection nobody cancelled: the
    /// poll must stop.
    receive_canceled_unasked,
    send_canceled_unasked,
    /// The caller writes into a receive's buffer while the receive is in flight: the
    /// simulator's poll must stop. The real type checks no buffer, so only the simulator
    /// has this case.
    receive_written_in_flight,
    // Controls.
    /// A receive to the entry in use: completes with the client's bytes, in its buffer.
    receive_peer,
    /// A receive after the first has completed: reads the client's next bytes.
    receive_after_receive,
    /// A cancel while a receive, or a send, is in flight: that one completes Canceled and
    /// the cancel reaches it.
    cancel_receive,
    cancel_send,
    /// A cancel after the first has completed: the entry is cancelled, but no cancel is in
    /// flight.
    cancel_after_cancel,
    /// A receive and a cancel to the entry in use with every slot filled: QueueFull, so the
    /// queue-full trip cases above would return it if their stop were missing.
    receive_queue_full,
    cancel_queue_full,
};

/// Which I/O type a `StopCall` case runs on. The epoll type runs the real type's cases on
/// the real type's table, so both real types stop the same calls.
pub const StopOn = enum(u8) { real, sim, epoll };

/// A call straight to the connection table's counts for one entry in use, with no I/O type
/// in between: through an I/O type `assertRoomFor` and the count checks come first, so
/// only these cases can show each count's own assertion.
pub const CountCall = enum(u8) {
    /// receiveSubmitted twice.
    receive_second,
    /// cancelSubmitted, then sendSubmitted or receiveSubmitted.
    send_after_cancel,
    receive_after_cancel,
    /// cancelSubmitted twice.
    cancel_second,
    // Controls: the second receive or cancel after the first has completed.
    receive_after_receive,
    cancel_after_cancel,
};

/// A call to the response writer (`cc.live.http_response.write`) on a buffer the harness
/// cuts from the middle of a larger array. Each response has status 200, one header field
/// and a four-byte body (empty in one control). A `_refused` case adds a field the writer
/// refuses (Connection, which it sets itself), so a missing check would return
/// HeaderReserved instead of tripping. A field or body placed inside holds the same bytes
/// it would hold outside, so only the overlap checks can tell the cases from the controls.
pub const ResponseCall = enum(u8) {
    /// The body points into the buffer. Either of two checks can stop it: the one at the
    /// top of `write`, or the copy's own check when the body is appended.
    body_inside,
    /// The same for a HEAD response, whose body is never copied: only the check at the top
    /// of `write` can stop it.
    body_inside_head,
    /// The body starts one byte before the buffer and ends inside it.
    body_straddles_start,
    /// The header name points into the buffer. The field check or the copy's check.
    name_inside,
    /// The header name starts on the buffer's last byte and runs past its end.
    name_straddles_end,
    /// The header value points into the buffer. The field check or the copy's check.
    value_inside,
    /// The name inside, then a refused field: `write` returns HeaderReserved before it
    /// copies anything, so only the field check can stop it.
    name_inside_refused,
    /// The value inside, then a refused field: only the field check can stop it.
    value_inside_refused,
    /// A field wholly outside, then one whose value is inside, then a refused field: the
    /// field check must look at every field, not only the first.
    value_inside_second_refused,
    // Controls.
    /// Body, name and value all outside the buffer, in the program's constant data.
    outside,
    /// The value and then the name end exactly where the buffer begins, and the body begins
    /// exactly where it ends: touching is not sharing a byte.
    adjacent,
    /// An empty body that points into the buffer: an empty slice shares no byte.
    empty_body_inside,
};

/// A call to the in-place response writer (`cc.live.http_response.writeInPlace`) on a
/// buffer of `head_room` plus the body's length (cut shorter where a case says so), from
/// the middle of a larger array, with the body already rendered after the room. Each
/// response has status 200 and one header field, outside the buffer unless a case says
/// otherwise. Each bounds case breaks exactly one of the writer's three preconditions by
/// one, and holds the other two at their bounds or inside them, so no other check in the
/// writer can stop it. Each value case meets every bound exactly, as `exact_fit` does, and
/// moves only the header value.
pub const InPlaceCall = enum(u8) {
    /// The body starts one byte past the room (`head_room + 1`) and ends exactly at the
    /// buffer's end, so it still fits: only the room assertion can stop it.
    offset_past_room,
    /// The body starts at `head_room` and its length runs one byte past the buffer's end:
    /// only the body-fits assertion can stop it.
    body_past_end,
    /// The buffer is cut one byte shorter than `head_room`, the body starts at `head_room`
    /// (the room assertion's bound) with length 0: only the offset-inside-the-buffer
    /// assertion can stop it.
    offset_past_buffer,
    /// The header value lies in the room, the bytes the head is written into. The check of
    /// every value against the buffer and the room's cursor both assert against it, so it
    /// pins neither alone, only both together.
    value_in_room,
    /// The header value lies over the body, after the room, which the room's cursor never
    /// sees: only the check of every value against the buffer can stop it.
    value_in_body,
    /// The header name lies over the body: only the check of every name against the
    /// buffer can stop it.
    name_in_body,
    /// The header value starts on the buffer's last byte and runs past its end: it shares
    /// a byte without lying inside, so a check for a value wholly inside lets it through.
    value_straddles_end,
    // Controls.
    /// The body starts at `head_room` and ends exactly at the buffer's end: the room and
    /// the body's bounds met exactly, so the write must succeed and return the exact
    /// response.
    exact_fit,
    /// The buffer is cut to exactly `head_room`, and an empty body starts at its end: the
    /// offset meets the room and the buffer's length exactly, so the write must succeed
    /// and return the exact head.
    empty_at_buffer_end,
    /// The body starts one byte before `head_room` and ends one byte before the buffer's
    /// end: inside every bound, so a check tightened to equality trips it.
    inside_bounds,
    /// The header value ends exactly where the buffer begins: touching is not sharing a
    /// byte, so an overlap check one byte too wide at the buffer's start trips it.
    value_before_buffer,
    /// The header value starts exactly where the buffer ends: the same at its end.
    value_after_buffer,
};

/// A call to the connection state machine's `transition`
/// (`cc.live.connection_state.transition`) on one pair of state and event. A pair the
/// machine doesn't list must stop the process on `transition`'s own panic, which names the
/// pair, not on an assertion: each trip pair is one `step` answers null for, and two of
/// them would also fail `transition`'s free-entry assertion if the panic were gone, so
/// only the panic's message tells the two apart.
pub const StateCall = enum(u8) {
    /// A receive's bytes on a free entry: free is left only by an accept. Without the
    /// panic, the free-entry assertion after it fires instead.
    free_received,
    /// An accept on a closing entry: only a free entry is accepted into. Without the
    /// panic, the same assertion fires instead.
    closing_accepted,
    /// A receive's bytes while writing: half-duplex, so no receive is in flight. Neither of
    /// `transition`'s assertions concerns this pair, so without the panic the call returns.
    writing_received,
    /// A refused request while reading a body: only a head can be refused. The null comes
    /// from the received event's own arm, not the state's; without the panic the call
    /// returns.
    reading_body_invalid,
    // Controls.
    /// A head's first bytes on an idle connection: reading_head, a receive, and the read
    /// deadline.
    idle_head_short,
    /// Nothing left in flight while closing: free, release, and the deadline cleared, the
    /// one listed pair that ends on free.
    closing_drained,
};

/// How a tripping case must stop: on a failed assertion, on the real type's panic for a
/// submitted execute, or on the state machine's panic for a pair it doesn't list. A control
/// case doesn't stop, and carries `.assertion` unused.
pub const Panic = enum(u8) { assertion, execute_placeholder, unlisted_transition };

/// The panic message a failed std.debug.assert gives: it fails through `unreachable`.
pub const message_assertion = "reached unreachable code";
/// How the real type's execute panic begins. A prefix, so rewording the explanation after
/// it doesn't break the case, but replacing the panic with an assertion does.
pub const message_execute_head = "io.real: execute is a simulator placeholder;";
/// How the state machine's panic for an unlisted pair begins. The harness matches this,
/// then the pair's state, ": event ", the event's name and a space, so the rest of the
/// message can be reworded, but not the part that names the pair.
pub const message_unlisted_head = "connection state ";

/// Cancels a full queue keeps in flight, each on an entry of its own (one cancel in flight
/// per connection), so the real and simulator tables hold that many entries more.
pub const cancels_fill: u32 = 64;

pub const sim_peer_index: u32 = 0;
pub const sim_reused_index: u32 = 1;
pub const sim_free_index: u32 = 2;
/// The first of the `cancels_fill` entries the simulator's queue-full fill cancels.
pub const sim_cancel_first: u32 = 3;
pub const sim_table_size: u32 = sim_cancel_first + cancels_fill;

comptime {
    assert(sim_peer_index < sim_table_size);
    assert(sim_reused_index < sim_table_size);
    assert(sim_free_index < sim_table_size);
    assert(sim_peer_index != sim_reused_index and sim_peer_index != sim_free_index);
    assert(sim_reused_index != sim_free_index);
}

pub const real_peer_id: u32 = 0;
pub const real_free_id: u32 = 1;
/// The first of the `cancels_fill` entries the real type's queue-full fill cancels.
pub const real_cancel_first: u32 = 2;
pub const real_table_size: u32 = real_cancel_first + cancels_fill;
/// The bytes the send control sends.
pub const real_send_bytes = "startup_trip";

comptime {
    assert(real_peer_id < real_table_size);
    assert(real_free_id < real_table_size);
    assert(real_peer_id != real_free_id);
    assert(real_send_bytes.len > 0);
}

pub const table_size: u32 = 4;
/// The one free entry; the harness acquires every entry, then releases this one. Every
/// call is made with this one entry free, so the tests show each check at that fill level.
pub const free_id: u32 = 1;
/// An entry in use and idle, and one in use and writing. Each entry's socket is
/// `socket_base + id`, so the writing entry holds socket 0.
pub const idle_id: u32 = 2;
pub const writing_id: u32 = 0;
pub const socket_base: i32 = 0;

comptime {
    assert(free_id < table_size);
    assert(idle_id < table_size);
    assert(writing_id < table_size);
    assert(free_id != idle_id and free_id != writing_id and idle_id != writing_id);
    assert(socket_base + @as(i32, writing_id) == 0);
}

pub const Target = union(enum) {
    startup_allocator: struct { phase: Phase, call: AllocatorCall },
    connection_table: TableCall,
    real_io: RealCall,
    sim_io: SimCall,
    stop: struct { on: StopOn, call: StopCall },
    table_count: CountCall,
    http_response: ResponseCall,
    http_response_in_place: InPlaceCall,
    connection_state: StateCall,
};

pub const Case = struct {
    name: []const u8,
    target: Target,
    trips: bool,
    /// How a tripping case must stop.
    panic: Panic = .assertion,
};

pub const Outcome = enum(u8) { trips, finishes };

fn onAllocator(name: []const u8, phase: Phase, call: AllocatorCall, outcome: Outcome) Case {
    assert(name.len > 0);
    // The running phase forbids every call, so a running case must trip.
    assert(phase != .running or outcome == .trips);
    return .{
        .name = name,
        .target = .{ .startup_allocator = .{ .phase = phase, .call = call } },
        .trips = outcome == .trips,
    };
}

fn onTable(name: []const u8, call: TableCall, outcome: Outcome) Case {
    assert(name.len > 0);
    // Table case names start with "table_", so the build log groups them.
    assert(std.mem.startsWith(u8, name, "table_"));
    return .{ .name = name, .target = .{ .connection_table = call }, .trips = outcome == .trips };
}

fn onReal(name: []const u8, call: RealCall, outcome: Outcome) Case {
    assert(name.len > 0);
    // Real-I/O case names start with "real_", so the build log groups them.
    assert(std.mem.startsWith(u8, name, "real_"));
    const panic: Panic = if (call == .submit_execute) .execute_placeholder else .assertion;
    // Only a tripping case has a panic to match.
    assert(panic == .assertion or outcome == .trips);
    return .{
        .name = name,
        .target = .{ .real_io = call },
        .trips = outcome == .trips,
        .panic = panic,
    };
}

fn onSim(name: []const u8, call: SimCall, outcome: Outcome) Case {
    assert(name.len > 0);
    // Simulator case names start with "sim_", so the build log groups them.
    assert(std.mem.startsWith(u8, name, "sim_"));
    return .{ .name = name, .target = .{ .sim_io = call }, .trips = outcome == .trips };
}

fn onStop(name: []const u8, on: StopOn, call: StopCall, outcome: Outcome) Case {
    // Named by their I/O type, so the build log groups them with its other cases.
    const prefix = switch (on) {
        .real => "real_",
        .sim => "sim_",
        .epoll => "epoll_",
    };
    assert(name.len > prefix.len);
    assert(std.mem.startsWith(u8, name, prefix));
    // Neither real type checks a receive buffer.
    assert(on == .sim or call != .receive_written_in_flight);
    return .{
        .name = name,
        .target = .{ .stop = .{ .on = on, .call = call } },
        .trips = outcome == .trips,
    };
}

fn onCount(name: []const u8, call: CountCall, outcome: Outcome) Case {
    // Grouped with the other connection-table cases in the build log.
    assert(name.len > "table_".len);
    assert(std.mem.startsWith(u8, name, "table_"));
    return .{ .name = name, .target = .{ .table_count = call }, .trips = outcome == .trips };
}

fn onResponse(name: []const u8, call: ResponseCall, outcome: Outcome) Case {
    assert(name.len > 0);
    // Response-writer case names start with "response_", so the build log groups them.
    assert(std.mem.startsWith(u8, name, "response_"));
    return .{ .name = name, .target = .{ .http_response = call }, .trips = outcome == .trips };
}

fn onInPlace(name: []const u8, call: InPlaceCall, outcome: Outcome) Case {
    // A name longer than its group prefix: the prefix alone names no call.
    assert(name.len > "response_in_place_".len);
    // In-place case names start with "response_in_place_", so the build log groups them
    // with the other response-writer cases.
    assert(std.mem.startsWith(u8, name, "response_in_place_"));
    return .{
        .name = name,
        .target = .{ .http_response_in_place = call },
        .trips = outcome == .trips,
    };
}

fn onState(name: []const u8, call: StateCall, outcome: Outcome) Case {
    // A name longer than its group prefix: the prefix alone names no call.
    assert(name.len > "state_".len);
    // State-machine case names start with "state_", so the build log groups them.
    assert(std.mem.startsWith(u8, name, "state_"));
    return .{
        .name = name,
        .target = .{ .connection_state = call },
        .trips = outcome == .trips,
        // Only a tripping case has a panic to match.
        .panic = if (outcome == .trips) .unlisted_transition else .assertion,
    };
}

pub const exit_finished: u8 = 0;
pub const exit_tripped: u8 = 42;
/// The arguments named no case. A bad argument must end the run with this code, never
/// pick a case or panic.
pub const exit_bad_argument: u8 = 7;

pub fn expectedExit(case: Case) u8 {
    assert(case.name.len > 0);
    assert(exit_finished != exit_tripped);
    return if (case.trips) exit_tripped else exit_finished;
}

/// Cases in the list. Each is one child process `zig build test` starts, and the compile
/// time checks over the list grow with it (their branch quotas are counted from this).
pub const cases_max: u32 = 192;

pub const cases = cases: {
    // Each entry's constructor checks its name at compile time: under 64 bytes, so at most
    // 64 branches an entry.
    @setEvalBranchQuota(64 * cases_max);
    break :cases [_]Case{
        // Every call the running phase forbids.
        onAllocator("alloc_running", .running, .alloc, .trips),
        onAllocator("resize_grow_running", .running, .resize_grow, .trips),
        onAllocator("resize_shrink_running", .running, .resize_shrink, .trips),
        onAllocator("resize_zero_running", .running, .resize_zero, .trips),
        onAllocator("remap_grow_running", .running, .remap_grow, .trips),
        onAllocator("remap_shrink_running", .running, .remap_shrink, .trips),
        onAllocator("free_running", .running, .free, .trips),
        onAllocator("get_allocator_running", .running, .get_allocator, .trips),
        onAllocator("finish_startup_running", .running, .finish_startup, .trips),
        // Shutdown allows frees only, and only of bytes that are live.
        onAllocator("alloc_shutdown", .shutdown, .alloc, .trips),
        onAllocator("resize_grow_shutdown", .shutdown, .resize_grow, .trips),
        onAllocator("resize_shrink_shutdown", .shutdown, .resize_shrink, .trips),
        onAllocator("remap_grow_shutdown", .shutdown, .remap_grow, .trips),
        onAllocator("remap_shrink_shutdown", .shutdown, .remap_shrink, .trips),
        onAllocator("free_oversize_shutdown", .shutdown, .free_oversize, .trips),
        onAllocator("begin_shutdown_shutdown", .shutdown, .begin_shutdown, .trips),
        onAllocator("get_allocator_shutdown", .shutdown, .get_allocator, .trips),
        onAllocator("finish_startup_shutdown", .shutdown, .finish_startup, .trips),
        // Startup allows frees too, but only of bytes that are live.
        onAllocator("free_oversize_startup", .startup, .free_oversize, .trips),
        // Phases move one step at a time: startup can't jump to shutdown.
        onAllocator("begin_shutdown_startup", .startup, .begin_shutdown, .trips),
        // Controls: the same calls where the phase allows them, so a harness bug on any call
        // path shows up as a failed control instead of a false trip.
        onAllocator("alloc_startup", .startup, .alloc, .finishes),
        onAllocator("resize_grow_startup", .startup, .resize_grow, .finishes),
        onAllocator("resize_shrink_startup", .startup, .resize_shrink, .finishes),
        onAllocator("remap_grow_startup", .startup, .remap_grow, .finishes),
        onAllocator("remap_shrink_startup", .startup, .remap_shrink, .finishes),
        onAllocator("free_startup", .startup, .free, .finishes),
        onAllocator("free_shutdown", .shutdown, .free, .finishes),
        onAllocator("resize_zero_shutdown", .shutdown, .resize_zero, .finishes),
        // The connection table: an entry not in use, or an id gone stale, can't be released,
        // read or moved, and only release frees an entry. The stale-socket pair pins the state
        // check even with a valid-looking socket; the stale trio pins the generation check.
        onTable("table_release_free", .release_free, .trips),
        onTable("table_get_free", .get_free, .trips),
        onTable("table_set_state_free", .set_state_free, .trips),
        onTable("table_release_free_stale_socket", .release_free_stale_socket, .trips),
        onTable("table_get_free_stale_socket", .get_free_stale_socket, .trips),
        onTable("table_set_state_to_free", .set_state_to_free, .trips),
        onTable("table_release_out_of_range", .release_out_of_range, .trips),
        onTable("table_get_out_of_range", .get_out_of_range, .trips),
        onTable("table_set_state_out_of_range", .set_state_out_of_range, .trips),
        onTable("table_lookup_out_of_range", .lookup_out_of_range, .trips),
        onTable("table_lookup_index_max", .lookup_index_max, .trips),
        onTable("table_release_stale", .release_stale, .trips),
        onTable("table_get_stale", .get_stale, .trips),
        onTable("table_set_state_stale", .set_state_stale, .trips),
        onTable("table_get_stale_top_bit", .get_stale_top_bit, .trips),
        onTable("table_send_completed_stale", .send_completed_stale, .trips),
        onTable("table_send_completed_free", .send_completed_free, .trips),
        onTable("table_send_completed_uncounted", .send_completed_uncounted, .trips),
        // A move the state machine doesn't make, on an entry in use with its scan empty:
        // only setState's check against the machine's moves can stop these.
        onTable("table_set_state_writing_to_head", .set_state_writing_to_head, .trips),
        onTable("table_set_state_head_to_idle", .set_state_head_to_idle, .trips),
        onTable("table_set_state_closing_to_writing", .set_state_closing_to_writing, .trips),
        // Controls with the same setups: moves the machine makes.
        onTable("table_set_state_head_to_body", .set_state_head_to_body, .finishes),
        onTable("table_set_state_closing_to_closing", .set_state_closing_to_closing, .finishes),
        // A release from a state other than closing: only release's state check stops these.
        onTable("table_release_idle", .release_idle, .trips),
        onTable("table_release_writing", .release_writing, .trips),
        onTable("table_release_idle_busy", .release_idle_busy, .trips),
        // Controls: the same calls on entries in use, idle and writing, and a release from
        // closing.
        onTable("table_get_idle", .get_idle, .finishes),
        onTable("table_set_state_to_writing", .set_state_to_writing, .finishes),
        onTable("table_get_writing", .get_writing, .finishes),
        onTable("table_set_state_to_idle", .set_state_to_idle, .finishes),
        onTable("table_release_closing", .release_closing, .finishes),
        // The real I/O type: its clock never steps back, it refuses an execute, a send must
        // name an entry in use (checked before the queue), an id in flight is refused before
        // the sends' share and the queue, it is set up during startup only, and a second
        // accept in flight is refused, before the queue.
        onReal("real_now_after_max", .now_after_max, .trips),
        onReal("real_submit_execute", .submit_execute, .trips),
        onReal("real_send_free", .send_free, .trips),
        onReal("real_send_free_stale_socket", .send_free_stale_socket, .trips),
        onReal("real_send_out_of_range", .send_out_of_range, .trips),
        onReal("real_send_free_slots_full", .send_free_slots_full, .trips),
        onReal("real_send_free_queue_full", .send_free_queue_full, .trips),
        onReal("real_send_duplicate_id_slots_full", .send_duplicate_id_slots_full, .trips),
        onReal("real_send_duplicate_id_queue_full", .send_duplicate_id_queue_full, .trips),
        onReal("real_init_running", .init_running, .trips),
        onReal("real_accept_second", .accept_second, .trips),
        onReal("real_accept_second_queue_full", .accept_second_queue_full, .trips),
        // Controls: the clock read once, a send to the entry in use, and that send on a full
        // ring.
        onReal("real_now_fresh", .now_fresh, .finishes),
        onReal("real_send_peer", .send_peer, .finishes),
        onReal("real_send_slots_full", .send_slots_full, .finishes),
        // The simulator: a send must name a live entry, checked through the table before the
        // queue, as on the real type: a stale id, the free entry, or an index past the table;
        // a send needs a table to check it against; an id in flight is refused before the
        // sends' share and the queue; a send that outlived its entry stops when it
        // completes; and a second accept in flight is refused, before the queue.
        onSim("sim_send_stale", .send_stale, .trips),
        onSim("sim_send_free", .send_free, .trips),
        onSim("sim_send_out_of_range", .send_out_of_range, .trips),
        onSim("sim_send_stale_queue_full", .send_stale_queue_full, .trips),
        onSim("sim_send_no_table", .send_no_table, .trips),
        onSim("sim_send_duplicate_id_queue_full", .send_duplicate_id_queue_full, .trips),
        onSim("sim_send_duplicate_id_slots_full", .send_duplicate_id_slots_full, .trips),
        onSim("sim_complete_released", .complete_released, .trips),
        onSim("sim_accept_second", .accept_second, .trips),
        onSim("sim_accept_second_queue_full", .accept_second_queue_full, .trips),
        // Controls: a send to the entry in use, and that send with every slot in use.
        onSim("sim_send_peer", .send_peer, .finishes),
        onSim("sim_send_queue_full", .send_queue_full, .finishes),
        // Receives and cancels, on both types: a second receive or a second cancel in
        // flight, and a send or a receive after a cancel (in flight or completed), each
        // stopped before the queue is checked; a Canceled nobody asked for, stopped at its
        // completion; and, on the simulator, a receive buffer written while in flight.
        onStop("real_receive_second", .real, .receive_second, .trips),
        onStop("real_receive_second_queue_full", .real, .receive_second_queue_full, .trips),
        onStop("real_send_after_cancel", .real, .send_after_cancel, .trips),
        onStop("real_send_after_cancel_queue_full", .real, .send_after_cancel_queue_full, .trips),
        onStop("real_receive_after_cancel", .real, .receive_after_cancel, .trips),
        onStop(
            "real_receive_after_cancel_queue_full",
            .real,
            .receive_after_cancel_queue_full,
            .trips,
        ),
        onStop("real_send_after_cancel_done", .real, .send_after_cancel_done, .trips),
        onStop(
            "real_send_after_cancel_done_queue_full",
            .real,
            .send_after_cancel_done_queue_full,
            .trips,
        ),
        onStop("real_receive_after_cancel_done", .real, .receive_after_cancel_done, .trips),
        onStop(
            "real_receive_after_cancel_done_queue_full",
            .real,
            .receive_after_cancel_done_queue_full,
            .trips,
        ),
        onStop("real_cancel_second", .real, .cancel_second, .trips),
        onStop("real_cancel_second_queue_full", .real, .cancel_second_queue_full, .trips),
        onStop("real_receive_canceled_unasked", .real, .receive_canceled_unasked, .trips),
        onStop("real_send_canceled_unasked", .real, .send_canceled_unasked, .trips),
        onStop("sim_receive_second", .sim, .receive_second, .trips),
        onStop("sim_receive_second_queue_full", .sim, .receive_second_queue_full, .trips),
        onStop("sim_send_after_cancel", .sim, .send_after_cancel, .trips),
        onStop("sim_send_after_cancel_queue_full", .sim, .send_after_cancel_queue_full, .trips),
        onStop("sim_receive_after_cancel", .sim, .receive_after_cancel, .trips),
        onStop(
            "sim_receive_after_cancel_queue_full",
            .sim,
            .receive_after_cancel_queue_full,
            .trips,
        ),
        onStop("sim_send_after_cancel_done", .sim, .send_after_cancel_done, .trips),
        onStop(
            "sim_send_after_cancel_done_queue_full",
            .sim,
            .send_after_cancel_done_queue_full,
            .trips,
        ),
        onStop("sim_receive_after_cancel_done", .sim, .receive_after_cancel_done, .trips),
        onStop(
            "sim_receive_after_cancel_done_queue_full",
            .sim,
            .receive_after_cancel_done_queue_full,
            .trips,
        ),
        onStop("sim_cancel_second", .sim, .cancel_second, .trips),
        onStop("sim_cancel_second_queue_full", .sim, .cancel_second_queue_full, .trips),
        onStop("sim_receive_canceled_unasked", .sim, .receive_canceled_unasked, .trips),
        onStop("sim_send_canceled_unasked", .sim, .send_canceled_unasked, .trips),
        onStop("sim_receive_written_in_flight", .sim, .receive_written_in_flight, .trips),
        // Controls on both types: the sequences the contract allows, and the fills the
        // queue-full cases use, which refuse a receive or a cancel the contract allows.
        onStop("real_receive_peer", .real, .receive_peer, .finishes),
        onStop("real_receive_after_receive", .real, .receive_after_receive, .finishes),
        onStop("real_cancel_receive", .real, .cancel_receive, .finishes),
        onStop("real_cancel_send", .real, .cancel_send, .finishes),
        onStop("real_cancel_after_cancel", .real, .cancel_after_cancel, .finishes),
        onStop("real_receive_queue_full", .real, .receive_queue_full, .finishes),
        onStop("real_cancel_queue_full", .real, .cancel_queue_full, .finishes),
        onStop("sim_receive_peer", .sim, .receive_peer, .finishes),
        onStop("sim_receive_after_receive", .sim, .receive_after_receive, .finishes),
        onStop("sim_cancel_receive", .sim, .cancel_receive, .finishes),
        onStop("sim_cancel_send", .sim, .cancel_send, .finishes),
        onStop("sim_cancel_after_cancel", .sim, .cancel_after_cancel, .finishes),
        onStop("sim_receive_queue_full", .sim, .receive_queue_full, .finishes),
        onStop("sim_cancel_queue_full", .sim, .cancel_queue_full, .finishes),
        // The real type's cases again on the epoll type: the same table, the same calls.
        onStop("epoll_receive_second", .epoll, .receive_second, .trips),
        onStop("epoll_receive_second_queue_full", .epoll, .receive_second_queue_full, .trips),
        onStop("epoll_send_after_cancel", .epoll, .send_after_cancel, .trips),
        onStop("epoll_send_after_cancel_queue_full", .epoll, .send_after_cancel_queue_full, .trips),
        onStop("epoll_receive_after_cancel", .epoll, .receive_after_cancel, .trips),
        onStop(
            "epoll_receive_after_cancel_queue_full",
            .epoll,
            .receive_after_cancel_queue_full,
            .trips,
        ),
        onStop("epoll_send_after_cancel_done", .epoll, .send_after_cancel_done, .trips),
        onStop(
            "epoll_send_after_cancel_done_queue_full",
            .epoll,
            .send_after_cancel_done_queue_full,
            .trips,
        ),
        onStop("epoll_receive_after_cancel_done", .epoll, .receive_after_cancel_done, .trips),
        onStop(
            "epoll_receive_after_cancel_done_queue_full",
            .epoll,
            .receive_after_cancel_done_queue_full,
            .trips,
        ),
        onStop("epoll_cancel_second", .epoll, .cancel_second, .trips),
        onStop("epoll_cancel_second_queue_full", .epoll, .cancel_second_queue_full, .trips),
        onStop("epoll_receive_canceled_unasked", .epoll, .receive_canceled_unasked, .trips),
        onStop("epoll_send_canceled_unasked", .epoll, .send_canceled_unasked, .trips),
        onStop("epoll_receive_peer", .epoll, .receive_peer, .finishes),
        onStop("epoll_receive_after_receive", .epoll, .receive_after_receive, .finishes),
        onStop("epoll_cancel_receive", .epoll, .cancel_receive, .finishes),
        onStop("epoll_cancel_send", .epoll, .cancel_send, .finishes),
        onStop("epoll_cancel_after_cancel", .epoll, .cancel_after_cancel, .finishes),
        onStop("epoll_receive_queue_full", .epoll, .receive_queue_full, .finishes),
        onStop("epoll_cancel_queue_full", .epoll, .cancel_queue_full, .finishes),
        // The table's counts called straight: each check of its own, with controls.
        onCount("table_receive_submitted_second", .receive_second, .trips),
        onCount("table_send_submitted_after_cancel", .send_after_cancel, .trips),
        onCount("table_receive_submitted_after_cancel", .receive_after_cancel, .trips),
        onCount("table_cancel_submitted_second", .cancel_second, .trips),
        onCount("table_receive_submitted_after_receive", .receive_after_receive, .finishes),
        onCount("table_cancel_submitted_after_cancel", .cancel_after_cancel, .finishes),
        // The response writer: the body, a header name or a header value that shares a byte
        // with the buffer being written would be read while it is overwritten. The `_head` and
        // `_refused` cases pin the earliest check, which no later copy backs up.
        onResponse("response_body_inside", .body_inside, .trips),
        onResponse("response_body_inside_head", .body_inside_head, .trips),
        onResponse("response_body_straddles_start", .body_straddles_start, .trips),
        onResponse("response_name_inside", .name_inside, .trips),
        onResponse("response_name_straddles_end", .name_straddles_end, .trips),
        onResponse("response_value_inside", .value_inside, .trips),
        onResponse("response_name_inside_refused", .name_inside_refused, .trips),
        onResponse("response_value_inside_refused", .value_inside_refused, .trips),
        onResponse("response_value_inside_second_refused", .value_inside_second_refused, .trips),
        // Controls: all three outside, all three touching the buffer's edges from outside, and
        // an empty body inside it. Each must write the exact response and nothing else.
        onResponse("response_outside", .outside, .finishes),
        onResponse("response_adjacent", .adjacent, .finishes),
        onResponse("response_empty_body_inside", .empty_body_inside, .finishes),
        // The in-place writer: a body offset past the room, a body past the buffer's end, and
        // an offset past a buffer shorter than the room, each one byte past its bound.
        onInPlace("response_in_place_offset_past_room", .offset_past_room, .trips),
        onInPlace("response_in_place_body_past_end", .body_past_end, .trips),
        onInPlace("response_in_place_offset_past_buffer", .offset_past_buffer, .trips),
        // A header field inside the buffer: a value in the room and over the body, a name over
        // the body, and a value from the buffer's last byte on.
        onInPlace("response_in_place_value_in_room", .value_in_room, .trips),
        onInPlace("response_in_place_value_in_body", .value_in_body, .trips),
        onInPlace("response_in_place_name_in_body", .name_in_body, .trips),
        onInPlace("response_in_place_value_straddles_end", .value_straddles_end, .trips),
        // Controls: the bounds met exactly, with a body that ends the buffer and with an empty
        // body at the buffer's end, and a body inside every bound. Each must write the exact
        // response.
        onInPlace("response_in_place_exact_fit", .exact_fit, .finishes),
        onInPlace("response_in_place_empty_at_buffer_end", .empty_at_buffer_end, .finishes),
        onInPlace("response_in_place_inside_bounds", .inside_bounds, .finishes),
        // Controls: a header value right before the buffer, and right after it.
        onInPlace("response_in_place_value_before_buffer", .value_before_buffer, .finishes),
        onInPlace("response_in_place_value_after_buffer", .value_after_buffer, .finishes),
        // The state machine: a pair it doesn't list stops the process on its own panic, from a
        // state's arm (free, closing, writing) and from the received event's arm (a body
        // refused).
        onState("state_free_received", .free_received, .trips),
        onState("state_closing_accepted", .closing_accepted, .trips),
        onState("state_writing_received", .writing_received, .trips),
        onState("state_reading_body_invalid", .reading_body_invalid, .trips),
        // Controls: a listed pair, and the one listed pair that ends on free. Each must return
        // its exact transition.
        onState("state_idle_head_short", .idle_head_short, .finishes),
        onState("state_closing_drained", .closing_drained, .finishes),
    };
};

/// The index of the case with exactly this name, or null.
pub fn find(name: []const u8) ?u32 {
    assert(cases.len > 0);
    assert(cases.len <= cases_max);
    for (cases, 0..) |case, index| {
        if (std.mem.eql(u8, case.name, name)) return @intCast(index);
    }
    return null;
}

/// An argument list that names no case, and what the harness must say about it on stderr.
pub const BadArguments = struct {
    arguments: []const []const u8,
    stderr: []const u8,
};

/// What the harness prints for each bad argument list; it prints from these, so the
/// expected text and the printed text are one.
pub const say_none = "startup_trip: expected one argument, a case name; got none\n";
pub const say_more = "startup_trip: expected one argument, a case name; got more\n";
pub const say_unknown_head = "startup_trip: no case is named \"";
pub const say_unknown_tail = "\"\n";

fn sayUnknown(comptime name: []const u8) []const u8 {
    return say_unknown_head ++ name ++ say_unknown_tail;
}

/// build.zig runs the harness with each list and expects `exit_bad_argument` and the
/// message: no argument, an unknown name, an empty name, a real name's prefix, a real name
/// with a trailing byte, a real name in the wrong case, a real name twice, an unknown name
/// before a real one, and a real name before an empty one.
pub const bad_arguments = [_]BadArguments{
    .{ .arguments = &.{}, .stderr = say_none },
    .{ .arguments = &.{"no_such_case"}, .stderr = sayUnknown("no_such_case") },
    .{ .arguments = &.{""}, .stderr = sayUnknown("") },
    .{ .arguments = &.{"alloc"}, .stderr = sayUnknown("alloc") },
    .{ .arguments = &.{"alloc_running_"}, .stderr = sayUnknown("alloc_running_") },
    .{ .arguments = &.{"ALLOC_RUNNING"}, .stderr = sayUnknown("ALLOC_RUNNING") },
    .{ .arguments = &.{ "alloc_running", "alloc_running" }, .stderr = say_more },
    .{ .arguments = &.{ "no_such_case", "alloc_running" }, .stderr = say_more },
    .{ .arguments = &.{ "alloc_running", "" }, .stderr = say_more },
};

pub const bad_arguments_max: u32 = 10;

comptime {
    // Each `find` compares a name against every case: with names under 64 bytes, at most
    // 64 branches a case, for each bad list.
    @setEvalBranchQuota(64 * cases_max * bad_arguments_max);
    for (cases) |case| assert(case.name.len < 64);
    assert(bad_arguments.len > 0);
    assert(bad_arguments.len <= bad_arguments_max);
    // Each list really names no case: one argument that matches a case would make that
    // run pass for the wrong reason.
    for (bad_arguments) |bad| {
        assert(bad.arguments.len != 1 or find(bad.arguments[0]) == null);
        assert(bad.stderr.len > 0);
    }
}

comptime {
    // Every case is visited once per enum value below. Each value has exactly one case, so
    // there are at most cases_max values in all and at most cases_max * cases_max turns of
    // the inner loops; doubled for the outer loops and std.enums.values.
    @setEvalBranchQuota(2 * cases_max * cases_max);
    // Every table call has exactly one case.
    for (std.enums.values(TableCall)) |call| {
        var found: u32 = 0;
        for (cases) |case| switch (case.target) {
            .connection_table => |case_call| found += @intFromBool(case_call == call),
            .startup_allocator,
            .real_io,
            .sim_io,
            .http_response,
            .http_response_in_place,
            .connection_state,
            .stop,
            .table_count,
            => {},
        };
        assert(found == 1);
    }
    // Every real-I/O call has exactly one case.
    for (std.enums.values(RealCall)) |call| {
        var found: u32 = 0;
        for (cases) |case| switch (case.target) {
            .real_io => |case_call| found += @intFromBool(case_call == call),
            .startup_allocator,
            .connection_table,
            .sim_io,
            .http_response,
            .http_response_in_place,
            .connection_state,
            .stop,
            .table_count,
            => {},
        };
        assert(found == 1);
    }
    // Every simulator call has exactly one case.
    for (std.enums.values(SimCall)) |call| {
        var found: u32 = 0;
        for (cases) |case| switch (case.target) {
            .sim_io => |case_call| found += @intFromBool(case_call == call),
            .startup_allocator,
            .connection_table,
            .real_io,
            .http_response,
            .http_response_in_place,
            .connection_state,
            .stop,
            .table_count,
            => {},
        };
        assert(found == 1);
    }
    // Every response-writer call has exactly one case.
    for (std.enums.values(ResponseCall)) |call| {
        var found: u32 = 0;
        for (cases) |case| switch (case.target) {
            .http_response => |case_call| found += @intFromBool(case_call == call),
            .startup_allocator,
            .connection_table,
            .real_io,
            .sim_io,
            .http_response_in_place,
            .connection_state,
            .stop,
            .table_count,
            => {},
        };
        assert(found == 1);
    }
    // Every in-place response-writer call has exactly one case.
    for (std.enums.values(InPlaceCall)) |call| {
        var found: u32 = 0;
        for (cases) |case| switch (case.target) {
            .http_response_in_place => |case_call| found += @intFromBool(case_call == call),
            .startup_allocator,
            .connection_table,
            .real_io,
            .sim_io,
            .http_response,
            .connection_state,
            .stop,
            .table_count,
            => {},
        };
        assert(found == 1);
    }
    // Every state-machine call has exactly one case.
    for (std.enums.values(StateCall)) |call| {
        var found: u32 = 0;
        for (cases) |case| switch (case.target) {
            .connection_state => |case_call| found += @intFromBool(case_call == call),
            .startup_allocator,
            .connection_table,
            .real_io,
            .sim_io,
            .http_response,
            .http_response_in_place,
            .stop,
            .table_count,
            => {},
        };
        assert(found == 1);
    }
    // Every receive-and-cancel call has exactly one case on each I/O type, but the poisoned
    // buffer, which only the simulator checks.
    for (std.enums.values(StopCall)) |call| {
        var found: [3]u32 = .{ 0, 0, 0 };
        for (cases) |case| switch (case.target) {
            .stop => |stop| found[@backingInt(stop.on)] += @intFromBool(stop.call == call),
            .startup_allocator,
            .connection_table,
            .real_io,
            .sim_io,
            .http_response,
            .http_response_in_place,
            .connection_state,
            .table_count,
            => {},
        };
        assert(found[@backingInt(StopOn.real)] == @intFromBool(call != .receive_written_in_flight));
        assert(found[@backingInt(StopOn.epoll)] == found[@backingInt(StopOn.real)]);
        assert(found[@backingInt(StopOn.sim)] == 1);
    }
    // Every table-count call has exactly one case.
    for (std.enums.values(CountCall)) |call| {
        var found: u32 = 0;
        for (cases) |case| switch (case.target) {
            .table_count => |case_call| found += @intFromBool(case_call == call),
            .startup_allocator,
            .connection_table,
            .real_io,
            .sim_io,
            .http_response,
            .http_response_in_place,
            .connection_state,
            .stop,
            => {},
        };
        assert(found == 1);
    }
    // Only real-I/O and state-machine cases expect a panic other than an assertion, and a
    // state-machine trip expects only the machine's own.
    for (cases) |case| switch (case.target) {
        .real_io => assert(case.panic != .unlisted_transition),
        .connection_state => assert(case.panic == (if (case.trips) Panic.unlisted_transition else Panic.assertion)),
        .startup_allocator,
        .connection_table,
        .sim_io,
        .http_response,
        .http_response_in_place,
        .stop,
        .table_count,
        => assert(case.panic == .assertion),
    };
}

comptime {
    assert(cases.len > 0);
    assert(cases.len <= cases_max);
    // A run picks its case by name, so each name must be unique.
    @setEvalBranchQuota(100_000);
    for (cases, 0..) |a, i| {
        for (cases[i + 1 ..]) |b| {
            assert(!std.mem.eql(u8, a.name, b.name));
        }
    }
}
