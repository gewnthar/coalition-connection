//! Accept workload for the simulation run (roadmap core 3a).
//!
//! Accepts go through the simulated I/O boundary into a connection table of `capacity`
//! entries. Each round keeps one accept waiting, as the server does
//! (`constants.accepts_in_flight_max`), until the table is full and `refusals_per_fill`
//! arrivals were refused, then lets connections leave until the table is empty. A model
//! beside the table predicts every answer: an arrival takes a free entry under a socket
//! never seen before, a refusal comes only when every entry is in use, and each accept
//! completes exactly once. After an
//! accept completes with Backpressure, the model expects every accept submitted within
//! `constants.io_accept_backpressure_wait_ns` to be refused with AcceptTooSoon, and the
//! first one after it to be taken; the workload waits by ticking, as the server loop will.
//! A few arrivals come from strangers, users other than the proxy's (`Sim.setStrangers`):
//! the model expects each to be refused with PeerRefused and to leave the table as it was,
//! full or not.
//!
//! Each completion folds its id and result into a trace hash, and the workload runs twice
//! per seed: both runs must match, count for count and completion for completion.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const io = cc.io;
const constants = cc.constants;
const connections = cc.live.connections;
const Sim = io.sim.Sim;
const Table = connections.Table;

pub const Error = error{InvariantBroken};

/// Entries in the workload's table. Reason: with one accept in flight, each arrival waits
/// about 9 ticks, so a fill takes about 10 ticks an entry; 512 entries fill in about 5,000
/// ticks, which leaves room for both rounds in one simulated run. Tests in
/// src/live/connections.zig and sim/connections.zig fill a full-size table directly.
const capacity: u32 = 512;
const fault_percent: u8 = 10;
const rounds: u32 = 2;
const refusals_per_fill: u32 = 8;
/// Arrivals from strangers, in percent of those that didn't fail. Reason: enough for
/// dozens a round, few enough that the fill estimate below still holds.
const stranger_percent: u8 = 5;

/// Accepts kept waiting while filling: as many as the server keeps.
const accepts_in_flight: u32 = constants.accepts_in_flight_max;
/// Connections that leave per tick while emptying.
const departures_per_tick: u32 = 64;

/// The listener every accept names. The simulator opens nothing, so any descriptor will do.
const listener: io.Socket = 3;

/// Ticks in the wait after a Backpressure; the simulator's clock moves in whole ticks.
const wait_ticks: u32 = @intCast(constants.io_accept_backpressure_wait_ns / constants.tick_ns);

/// One accept is in flight at a time and waits 8 ticks on average, plus the tick it is
/// submitted on, so a fill of `capacity` entries, with a tenth of accepts failing, takes
/// about 10 ticks an entry: 5,120 ticks. Top-ups also pause for about 30 waits per fill
/// (a Backpressure per 20 accepts or so). Measured: 4,658 to 5,217 ticks a fill on seeds 1
/// to 8 with 10-tick waits, before strangers, which add about one arrival in twenty. Three times the estimate is a margin no valid seed comes near,
/// and it grows with the wait, so a longer wait can't make a valid seed run out of ticks.
/// A phase that runs out of ticks is a failure, not a hang.
const phase_ticks_max: u32 = 3 * (10 * capacity + 30 * wait_ticks);

/// Ids in flight, tracked by id modulo the window. An id stays in flight for at most
/// `sim_completion_delay_ticks_max + 1` ticks, and at most `accepts_in_flight` ids are
/// handed out per tick, so two ids in flight never share an entry.
const outstanding_window: u32 = 64;

const completions_batch: u32 = 64;

comptime {
    assert(fault_percent <= constants.sim_fault_percent_max);
    assert(accepts_in_flight <= constants.io_operations_in_flight_max);
    assert(capacity > 0 and capacity <= constants.http_connections_max);
    assert((constants.sim_completion_delay_ticks_max + 1) * accepts_in_flight < outstanding_window);
    // Every phase of every round fits in one simulated run.
    assert(@as(u64, rounds) * 2 * phase_ticks_max < constants.sim_ticks_max);
    // The model's wait in ticks is exactly the simulator's wait in nanoseconds.
    assert(@as(u64, wait_ticks) * constants.tick_ns == constants.io_accept_backpressure_wait_ns);
}

/// What a run did. Two runs with the same seed must match field for field.
pub const Counts = struct {
    submitted: u32 = 0,
    accepted: u32 = 0,
    refused: u32 = 0,
    peer_down: u32 = 0,
    backpressure: u32 = 0,
    /// Arrivals from strangers, refused with PeerRefused.
    strangers: u32 = 0,
    /// Accepts refused with AcceptTooSoon while the wait after a Backpressure ran.
    too_soon: u32 = 0,
    departures: u32 = 0,
    peak: u32 = 0,
    /// An FNV-style hash, one 64-bit word at a time, over every completion's id and result
    /// and every departure, in order.
    trace: u64 = fnv_offset,
};

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

const Workload = struct {
    sim: Sim,
    table: *Table,
    random: std.Random,
    counts: Counts,
    next_id: io.OperationId,
    outstanding: [outstanding_window]bool,
    /// The socket each entry in use holds, or -1.
    sockets: [capacity]io.Socket,
    /// The id each entry in use was accepted under; meaningful only where `sockets` isn't -1.
    peers: [capacity]io.PeerId,
    in_use: u32,
    /// The largest socket an arrival got; the simulator never hands one out twice.
    socket_last: io.Socket,
    /// The model's wait: when an accept may be submitted again after a Backpressure, or
    /// null when none is running.
    resume_tick: ?u32,
};

/// The window entry for `id`, which must be handed out now or still recent enough that no
/// newer id shares its entry.
fn windowIndex(w: *const Workload, id: io.OperationId) u32 {
    assert(id <= w.next_id);
    assert(w.next_id - id < outstanding_window);
    return @intCast(id % outstanding_window);
}

/// Folds one value into the trace hash.
fn trace(counts: *Counts, value: u64) void {
    assert(counts.submitted > 0); // Only completions and departures write the trace.
    assert(counts.departures <= counts.accepted); // Only an accepted connection leaves.
    counts.trace = (counts.trace ^ value) *% fnv_prime;
}

/// Submits accepts until `accepts_in_flight` wait, or until one is refused because the
/// wait after a Backpressure is still running, which the model must predict either way.
/// The model counts the wait in ticks, not through the simulator's clock arithmetic.
fn topUp(w: *Workload) Error!void {
    assert(w.sim.in_flight <= accepts_in_flight);
    const submitted_before = w.counts.submitted;
    var submissions: u32 = 0;
    var waiting = false;
    fill: while (w.sim.in_flight < accepts_in_flight) : (submissions += 1) {
        assert(submissions < accepts_in_flight); // Each one adds to what is in flight.
        const entry = &w.outstanding[windowIndex(w, w.next_id)];
        if (entry.*) return error.InvariantBroken; // The window is too small.
        const tick = w.sim.ticks;
        const too_soon = if (w.resume_tick) |resume_tick| tick < resume_tick else false;
        const submission: io.Submission = .{ .id = w.next_id, .operation = .{ .accept = .{ .listener = listener } } };
        w.sim.submit(submission) catch |err| switch (err) {
            // Fewer than the ring's depth are ever in flight here, and all are accepts.
            error.QueueFull, error.SlotsKeptForAccepts, error.CancelsFull => return error.InvariantBroken,
            error.AcceptTooSoon => {
                if (!too_soon) return error.InvariantBroken; // Refused with the wait over.
                w.counts.too_soon += 1;
                trace(&w.counts, 4 | (@as(u64, tick) << 8));
                waiting = true;
                break :fill; // Waits by ticking; the next top-up tries again.
            },
        };
        if (too_soon) return error.InvariantBroken; // Taken while the wait still ran.
        w.resume_tick = null;
        entry.* = true;
        w.next_id += 1;
        w.counts.submitted += 1;
    }
    // Full, or stopped by a wait the model predicted.
    assert(w.sim.in_flight == accepts_in_flight or (waiting and w.resume_tick.? > w.sim.ticks));
    assert(w.counts.submitted - submitted_before <= accepts_in_flight);
}

/// Checks one completion against the model and applies it.
fn check(w: *Workload, completion: io.Completion) Error!void {
    assert(w.in_use <= capacity);
    if (completion.id >= w.next_id) return error.InvariantBroken;
    const entry = &w.outstanding[windowIndex(w, completion.id)];
    if (!entry.*) return error.InvariantBroken; // Completed twice, or never submitted.
    entry.* = false;
    if (completion.result != .accept) return error.InvariantBroken;
    const peer = completion.result.accept catch |err| {
        const outcome: u64 = switch (err) {
            error.TableFull => refused: {
                if (w.in_use != capacity) return error.InvariantBroken; // Refused with room.
                w.counts.refused += 1;
                break :refused 1;
            },
            error.PeerDown => peer_down: {
                w.counts.peer_down += 1;
                break :peer_down 2;
            },
            error.Backpressure => backpressure: {
                w.counts.backpressure += 1;
                // Starts the wait, or starts it again, from the time of this poll.
                w.resume_tick = w.sim.ticks + wait_ticks;
                break :backpressure 3;
            },
            // A stranger takes no entry, so the table must be as the model left it.
            error.PeerRefused => stranger: {
                if (w.table.count() != w.in_use) return error.InvariantBroken;
                w.counts.strangers += 1;
                break :stranger 5;
            },
        };
        trace(&w.counts, 1 | (outcome << 8) | (completion.id << 16));
        return;
    };
    const index = @as(connections.IdParts, @bitCast(peer)).index;
    if (index >= capacity or w.sockets[index] != -1) return error.InvariantBroken;
    const socket = w.table.get(peer).socket;
    if (socket <= w.socket_last) return error.InvariantBroken; // A socket handed out twice.
    w.socket_last = socket;
    w.sockets[index] = socket;
    w.peers[index] = peer;
    w.in_use += 1;
    w.counts.accepted += 1;
    w.counts.peak = @max(w.counts.peak, w.in_use);
    trace(&w.counts, 2 | (@as(u64, index) << 8) | (completion.id << 32));
    // The simulator took the entries for a whole poll at once, in completion order, so the
    // model catches up with the table only at the end of the batch (`drain` checks it).
    assert(w.in_use <= w.table.count());
}

/// Takes every completion that is due.
fn drain(w: *Workload) Error!void {
    assert(w.counts.submitted >= w.sim.completed);
    assert(w.sim.in_flight <= accepts_in_flight);
    var completions: [completions_batch]io.Completion = undefined;
    // At most `accepts_in_flight` are in flight, so this many full batches take them all.
    const batches_max = accepts_in_flight / completions_batch + 1;
    var batches: u32 = 0;
    while (batches < batches_max) : (batches += 1) {
        const count = w.sim.poll(&completions);
        for (completions[0..count]) |completion| try check(w, completion);
        if (count < completions_batch) break;
    }
    if (batches == batches_max) return error.InvariantBroken;
    if (w.table.count() != w.in_use) return error.InvariantBroken;
}

/// Releases a random connection in use, found by probing from a random entry.
fn depart(w: *Workload) Error!void {
    assert(w.in_use > 0);
    var index = w.random.uintLessThan(u32, capacity);
    var probes: u32 = 0;
    while (w.sockets[index] == -1) : (probes += 1) {
        assert(probes < capacity); // At least one entry is in use.
        index = (index + 1) % capacity;
    }
    const peer = w.peers[index];
    // Closing first, as the state machine frees an entry. The workload never sends, so the
    // table must not refuse the release.
    w.table.setState(peer, .closing);
    const socket = w.table.release(peer) catch |err| switch (err) {
        error.OperationsInFlight => return error.InvariantBroken,
    };
    if (socket != w.sockets[index]) return error.InvariantBroken;
    w.sockets[index] = -1;
    w.in_use -= 1;
    w.counts.departures += 1;
    trace(&w.counts, 3 | (@as(u64, index) << 8));
    assert(w.in_use == w.table.count());
}

/// Keeps accepts waiting until the table is full and `refusals_per_fill` more arrivals
/// were refused.
fn fill(w: *Workload) Error!void {
    const refused_before = w.counts.refused;
    var ticks: u32 = 0;
    while (w.counts.refused - refused_before < refusals_per_fill) : (ticks += 1) {
        if (ticks == phase_ticks_max) return error.InvariantBroken;
        try topUp(w);
        w.sim.tick();
        try drain(w);
    }
    // A refusal comes only with every entry in use, and nothing leaves while filling.
    assert(w.table.count() == capacity);
    assert(w.in_use == capacity);
}

/// Stops accepting, lets the waiting accepts finish, and empties the table.
fn empty(w: *Workload) Error!void {
    var ticks: u32 = 0;
    while (w.in_use > 0 or w.sim.in_flight > 0) : (ticks += 1) {
        if (ticks == phase_ticks_max) return error.InvariantBroken;
        var departures: u32 = 0;
        while (departures < departures_per_tick and w.in_use > 0) : (departures += 1) try depart(w);
        w.sim.tick();
        try drain(w);
    }
    assert(w.sim.in_flight == 0);
    assert(w.table.count() == 0);
}

/// After every round: each accept completed once, the table reached its limit and refused
/// past it, and every fault the simulator drew was seen.
fn checkEnd(w: *const Workload) Error!void {
    const counts = w.counts;
    assert(w.in_use == 0);
    assert(w.sim.in_flight == 0);
    for (w.outstanding) |entry| if (entry) return error.InvariantBroken;
    if (counts.peak != capacity) return error.InvariantBroken;
    if (counts.refused < rounds * refusals_per_fill) return error.InvariantBroken;
    if (counts.accepted != counts.departures) return error.InvariantBroken;
    const completed = counts.accepted + counts.refused + counts.peer_down + counts.backpressure + counts.strangers;
    if (completed != counts.submitted or w.sim.completed != counts.submitted) return error.InvariantBroken;
    if (w.sim.accepted != counts.accepted or w.sim.refused != counts.refused) return error.InvariantBroken;
    if (counts.peer_down == 0 or counts.backpressure == 0) return error.InvariantBroken;
    // Every stranger was refused through the simulator's peer check, and some came.
    if (counts.strangers == 0 or w.sim.peer_check.refused != counts.strangers) return error.InvariantBroken;
    // A Backpressure while filling is followed by a top-up within the wait, so some accepts
    // were refused, and the simulator counted exactly those.
    if (counts.too_soon == 0 or w.sim.accept_wait.refused != counts.too_soon) return error.InvariantBroken;
    if (w.sim.faults.accept_peer_down != counts.peer_down) return error.InvariantBroken;
    if (w.sim.faults.accept_backpressure != counts.backpressure) return error.InvariantBroken;
    // Only accepts were submitted, so no other fault was drawn.
    if (w.sim.faults.total() != counts.peer_down + counts.backpressure) return error.InvariantBroken;
}

fn runOnce(seed: u64, w: *Workload) Error!Counts {
    const budget: u64 = @as(u64, capacity) * connections.entry_bytes;
    var startup = cc.StartupAllocator.init(std.heap.page_allocator, budget);
    const gpa = startup.allocator();
    var table = Table.init(gpa, capacity) catch return error.InvariantBroken;
    assert(startup.bytes_live == budget); // Exactly its own bytes: nothing hidden.
    startup.finishStartup();

    var prng: std.Random.DefaultPrng = .init(seed ^ 0xacce_9700);
    w.* = .{
        .sim = .init(seed, fault_percent),
        .table = &table,
        .random = prng.random(),
        .counts = .{},
        .next_id = 0,
        .outstanding = @splat(false),
        .sockets = @splat(-1),
        .peers = undefined,
        .in_use = 0,
        .socket_last = -1,
        .resume_tick = null,
    };
    w.sim.attachTable(&table);
    w.sim.setStrangers(stranger_percent);
    var round: u32 = 0;
    errdefer std.debug.print("sim: accepts failed in round {d} at tick {d}\n", .{ round, w.sim.ticks });
    while (round < rounds) : (round += 1) {
        try fill(w);
        try empty(w);
        table.assertInvariants();
    }
    assert(round == rounds);
    try checkEnd(w);

    startup.beginShutdown();
    table.deinit(gpa);
    if (startup.bytes_live != 0) return error.InvariantBroken;
    return w.counts;
}

/// Runs the workload twice with the same seed and checks that both runs did the same
/// thing, completion for completion.
pub fn run(seed: u64) Error!Counts {
    // The workload holds a Sim and a model of several KiB, so it lives in static memory
    // rather than on the stack. Each run starts it afresh.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset); // The runs did something to compare.
    assert(counts.submitted > capacity);
    return counts;
}
