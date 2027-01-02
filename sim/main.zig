//! Deterministic simulation run: `zig build sim -Dseed=<n>`.
//!
//! Placeholder workload: each tick submits one send and one statement through the simulated
//! I/O boundary, draws a nonce, advances time, and takes every completion that is due.
//! Completions arrive after seeded delays and out of order, with faults of every kind and
//! short sends injected, and the run checks its invariants every tick: each operation
//! completes exactly once, with the kind it was submitted as. The sends go to `peers`
//! connections held in a connection table, through the same table calls the real type
//! makes: each send is counted on its entry while in flight, a release tried just after a
//! send is refused with OperationsInFlight and changes nothing, and once everything has arrived
//! every entry counts no sends and releases. Then a second workload drives
//! the connection table past its limit and empties it again (sim/connections.zig), a
//! third fills a smaller table through simulated accepts, one at a time
//! (sim/accepts.zig), a fourth sticks sends and drops their connections on a write
//! deadline, as the server loop will (sim/drops.zig), and a fifth drives byte-at-a-time
//! clients through the connection state machine with receives, deadlines, drops and
//! cancels (sim/receives.zig), and a sixth runs Postgres queries through the pool against
//! a scripted server, with logins and answers that hang past their deadlines
//! (sim/pg_queries.zig), another boots databases through the schema migrations while
//! steps are refused and connections are lost before and after their commits
//! (sim/pg_migrations.zig), and a seventh does the same for Valkey's login and commands
//! (sim/valkey_commands.zig), and an eighth logs pilots in, serves their requests and logs
//! them out through sessions and waiting logins in a scripted Valkey (sim/sessions.zig), and
//! a ninth loads EVE's signing keys through the outgoing pool while SSO goes down and
//! rotates its key and tokens name made-up keys (sim/sso_keys.zig), and a tenth drives the
//! Valkey pool from the loop over a scripted host that goes down, restarts and slows, checked
//! against a model of its store (sim/valkey_loop.zig), and an eleventh logs pilots in
//! through the server loop's login routes while SSO goes down and Valkey crashes
//! (sim/login.zig), and a twelfth drives the Postgres pool from the loop, signing in with
//! SCRAM, over a scripted host that goes down, restarts and slows (sim/pg_loop.zig), and a
//! thirteenth queues ESI requests through a scripted pool that slows, refuses and answers
//! out of order (sim/esi_queue.zig), and a fourteenth runs it against a scripted ESI
//! that keeps its own rate-limit windows and misbehaves (sim/esi_limits.zig), and a
//! fifteenth reads paged data that changes between pages, through restarts
//! (sim/esi_pages.zig). The scope-grant workload runs pilots' feature choices, grants,
//! racing logins, removals and revoked tokens against the stand-in (sim/grants.zig). The
//! character read workload runs pilots' read jobs through the ESI queue, a scripted SSO and
//! a model of Postgres, with ticks, grants and removals racing them (sim/character_reads.zig).
//! The alerts workload runs the alerts sweep over a model of its claim, with choices,
//! ticks, tokens and queues changing between a read and its judgment (sim/alerts.zig).
//! The alert email workload runs the alert email sweep over a model of its statements, with
//! alerts, choices and addresses changing between a read and its queueing, Postgres failing
//! and restarts (sim/alert_mail.zig). As
//! components land, each one joins this loop as a real workload (logins, ESI polling, live
//! updates). A failing seed replays exactly. On seed 1, the seed CI runs, each workload's
//! trace and counts must also equal the values pinned below, so a change in what a run
//! does fails even when both runs of the seed still agree.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");
const build_options = @import("build_options");
const connection_workload = @import("connections.zig");
const accept_workload = @import("accepts.zig");
const drop_workload = @import("drops.zig");
const receive_workload = @import("receives.zig");
const pg_query_workload = @import("pg_queries.zig");
const pg_migration_workload = @import("pg_migrations.zig");
const valkey_command_workload = @import("valkey_commands.zig");
const session_workload = @import("sessions.zig");
const sso_key_workload = @import("sso_keys.zig");
const valkey_loop_workload = @import("valkey_loop.zig");
const login_workload = @import("login.zig");
const pg_loop_workload = @import("pg_loop.zig");
const esi_queue_workload = @import("esi_queue.zig");
const esi_limits_workload = @import("esi_limits.zig");
const esi_pages_workload = @import("esi_pages.zig");
const affiliation_workload = @import("affiliation.zig");
const names_workload = @import("names.zig");
const alerts_workload = @import("alerts.zig");
const planet_alerts_workload = @import("planet_alerts.zig");
const contract_alerts_workload = @import("contract_alerts.zig");
const project_alerts_workload = @import("project_alerts.zig");
const industry_alerts_workload = @import("industry_alerts.zig");
const den_alerts_workload = @import("den_alerts.zig");
const stockpile_alerts_workload = @import("stockpile_alerts.zig");
const sde_workload = @import("sde.zig");
const industry_workload = @import("industry.zig");
const book_workload = @import("book.zig");
const time_in_game_workload = @import("time_in_game.zig");
const contact_keys_workload = @import("contact_keys.zig");
const alert_mail_workload = @import("alert_mail.zig");
const alert_hooks_workload = @import("alert_hooks.zig");
const grants_workload = @import("grants.zig");
const character_reads_workload = @import("character_reads.zig");

const io = cc.io;
const constants = cc.constants;
const connections = cc.live.connections;
const Sim = io.sim.Sim;

/// Lets this program use `io.sim.Sim`; see src/io/sim.zig.
pub const io_simulation = true;

const fault_percent: u8 = 10;
const peers: u32 = 64;
const completions_batch: u32 = 64;
const message = "event";

/// Ticks left at the end for every delayed completion to arrive.
const drain_ticks: u32 = constants.sim_completion_delay_ticks_max + 1;
const workload_ticks: u32 = constants.sim_ticks_max - drain_ticks;

/// Ids in flight, tracked by id modulo the window. Two ids per tick for at most
/// `drain_ticks` ticks are in flight at once, far fewer than the window, so two ids in flight
/// never share an entry.
const outstanding_window: u32 = 1024;

/// InvariantBroken: a workload broke a rule it checks. TraceChanged: a workload kept its
/// rules, but on the pinned seed its trace or counts are no longer the pinned values.
const SimError = error{ InvariantBroken, TraceChanged };

/// The seed CI runs (`zig build sim -Dseed=1`); only this seed's runs are pinned.
const pinned_seed: u64 = 1;

/// What each workload must produce on `pinned_seed`, on commit 9bc005a with Zig 0.17.1, in
/// Debug and ReleaseSafe alike: its trace (the value its "trace=" line prints) and a digest
/// of every count it kept (`digest`). Each traced workload checks that two runs of one seed
/// agree, but that passes when a change alters what a trace word means, which moves a run
/// makes or how often it makes them; a pinned value fails it. A change that moves a value,
/// to a workload, the simulator or the code they drive, updates it here in the same commit
/// and says why it moved. So does a move to a new Zig release, since the runs draw from the
/// standard library's PRNG, whose sequence a release may change: the mismatch line prints
/// the new value to pin.
const Pin = struct { trace: u64, counts: u64 };
const pinned = struct {
    /// The send workload keeps no trace; its counts are pinned alone.
    const sends_counts: u64 = 0x04f075b418aed99e;
    const connections: Pin = .{ .trace = 0xf6d979f476af13f8, .counts = 0x818efbdae248ebcc };
    const accepts: Pin = .{ .trace = 0xda27721bd366576c, .counts = 0xf6aadac9a838b64f };
    const drops: Pin = .{ .trace = 0x498bfd03c452efde, .counts = 0x4f740b1b9d67a17f };
    /// Moved when each client began spelling its connection's id and cancels began to miss.
    const receives: Pin = .{ .trace = 0xb02bb48413142ef7, .counts = 0xad2a1731be61b9d9 };
    /// Added with the Postgres query workload.
    const pg_queries: Pin = .{ .trace = 0x0ae31a47222c8cd8, .counts = 0x695631fcb56ce995 };
    /// Added with the Postgres migration workload; moved when steps began
    /// carrying their hashes and some boots began running an edited binary.
    const pg_migrations: Pin = .{ .trace = 0xb3d015d43f5b6469, .counts = 0x16199c672e937015 };
    /// Added with the Valkey command workload; moved when push answers began naming lists
    /// as long as the values pushed, longer or shorter, and short ones got their own count;
    /// moved again when jobs began drawing SET XX KEEPTTL.
    const valkey_commands: Pin = .{ .trace = 0x042a75dc9943758f, .counts = 0xaecd4f927934ed6c };
    /// Added with the session workload.
    const sessions: Pin = .{ .trace = 0x45042216253e7f05, .counts = 0xc37e821005d6fe13 };
    const sso_keys: Pin = .{ .trace = 0x2e13576d44676af6, .counts = 0xac6a668711c4752c };
    /// Added with the Valkey loop workload.
    const valkey_loop: Pin = .{ .trace = 0x7426f3620e740470, .counts = 0x6fb78808b664131e };
    /// Added with the login workload; moved when callbacks began linking characters in
    /// Postgres, which restarts now and then.
    const login: Pin = .{ .trace = 0x78c1c0a3e1600bdd, .counts = 0xb074f8076a24c066 };
    /// Added with the Postgres loop workload.
    const pg_loop: Pin = .{ .trace = 0x2d9cd44758b52031, .counts = 0x6c81265bbaa3fae7 };
    /// The ESI queue workload (sim/esi_queue.zig); moved when POST /universe/names joined
    /// the routes it draws from, again when GET /characters/{id}/online did, and with the
    /// inventory routes, again with GET /universe/structures/{id}, with the price routes,
    /// with the planets routes, with the projects routes, with the industry jobs route, and
    /// with the mercenary den routes.
    const esi_queue: Pin = .{ .trace = 0x765df696b46898d1, .counts = 0x20fcfd19a5f8ce59 };
    /// The ESI rate-limit workload (sim/esi_limits.zig); moved with the queue's, and when
    /// structures' route joined with a group of its own, again with the price routes, and
    /// with the planets routes, with the projects routes, which share a group, and with the
    /// industry jobs route, in a group of its own, and with the mercenary den routes, in two.
    const esi_limits: Pin = .{ .trace = 0x68b799968c190260, .counts = 0xc0c7d1433706d6c0 };
    /// The ESI paged-read workload (sim/esi_pages.zig).
    const esi_pages: Pin = .{ .trace = 0xd13ed18145077a1c, .counts = 0x50f264d6737800ca };
    /// The affiliation sweep workload (sim/affiliation.zig).
    const affiliation: Pin = .{ .trace = 0x30fd5f53032d57f2, .counts = 0x4f7ff77790c603c5 };
    /// The key-rotation workload (sim/contact_keys.zig); moved when Discord webhooks joined
    /// the sweep.
    const contact_keys: Pin = .{ .trace = 0x4186fdfa7cccc0ad, .counts = 0xc552aed24122dadc };
    /// The scope-grant workload (sim/grants.zig); moved when Inventory added two scopes,
    /// when Planets added one, when Corporation projects did, when Industry jobs did, and
    /// when Mercenary dens added two.
    const grants: Pin = .{ .trace = 0x65d02f5b4d41287f, .counts = 0x55faba7a1a8700a9 };
    /// The alerts sweep workload (sim/alerts.zig); moved when a job for a character whose
    /// read runs waited for it, as the real read jobs keep it.
    const alerts: Pin = .{ .trace = 0xe047996d33d3446a, .counts = 0x5fc2ee1917bbff8d };
    /// Added with the planet extractor alerts' workload.
    const planet_alerts: Pin = .{ .trace = 0xd5052b2defbfdd9e, .counts = 0x7ba5b4100df144b4 };
    const contract_alerts: Pin = .{ .trace = 0x90318aed73ce6fb0, .counts = 0xa1ba64d2fd5ad857 };
    /// Added with the project alerts workload.
    const project_alerts: Pin = .{ .trace = 0x32f24a1ae56dc972, .counts = 0x858012fd3c0d97b7 };
    /// Added with the mercenary den alerts workload.
    const den_alerts: Pin = .{ .trace = 0xcf497440e0b13e40, .counts = 0xf5b42c7065ef181c };
    /// Added with the stockpile alerts workload.
    const stockpile_alerts: Pin = .{ .trace = 0x36b681052853b44b, .counts = 0x1b575c0c292c5a2c };
    /// Added with the industry job alerts workload; moved when granting access again came to
    /// wake a refused watch at once.
    const industry_alerts: Pin = .{ .trace = 0xd2095e238fd22a89, .counts = 0xc41d6cbe3225be5d };
    /// The alert email workload (sim/alert_mail.zig).
    const alert_mail: Pin = .{ .trace = 0x5da28bee45ae24d3, .counts = 0xd039c8ffc527fa83 };
    /// The Discord alert workload (sim/alert_hooks.zig).
    const alert_hooks: Pin = .{ .trace = 0xf7c3f70304c170d7, .counts = 0x571d07ae7cf4841b };
    /// The name sweep workload (sim/names.zig).
    const names: Pin = .{ .trace = 0x1f2c1eac6f3da38f, .counts = 0xaaf7b16a0297ad42 };
    /// The static data workload (sim/sde.zig); moved when a table's address began to
    /// redirect to its file, as CCP's does, which adds a request to most loads, and when
    /// blueprints joined, with releases that change them alone.
    /// The price read workload (sim/industry.zig).
    const industry: Pin = .{ .trace = 0x77d01fcf9051d88d, .counts = 0x5aa96a7d0ba74dc3 };
    /// The industry book workload (sim/book.zig).
    const book: Pin = .{ .trace = 0x101d32c2d14e82cf, .counts = 0x8194e115ba2481b7 };
    /// The time in game workload (sim/time_in_game.zig): counts only, as it keeps no trace.
    const time_in_game_counts: u64 = 0x312f52a5e175dd56;
    const sde: Pin = .{ .trace = 0xe23af70495a09814, .counts = 0x495f2fc169917ac3 };
    /// The character read workload (sim/character_reads.zig); moved when a full claim of
    /// the sweep came to send the next one at once, and when each read came to ask for the
    /// names of the structures its items are in, when planets became a part, and when a
    /// claimed character that has a job came to be read after it, and when projects became
    /// a part, when industry jobs did, when mercenary dens did, and when last time in game came
    /// to be read every half hour to every hour.
    const character_reads: Pin = .{ .trace = 0xecb868e84130dd84, .counts = 0x56a42a08de20efd5 };
};

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

/// Folds every field of `counts`, each an unsigned integer of at most 64 bits, into one
/// value (FNV-1a over the fields in declaration order), so a pin covers every count a run
/// kept, including those main doesn't print.
fn digest(counts: anytype) u64 {
    const names = comptime std.meta.fieldNames(@TypeOf(counts));
    comptime assert(names.len > 0 and names.len <= 64);
    var hash: u64 = fnv_offset;
    inline for (names) |name| {
        const value: u64 = @field(counts, name);
        hash = (hash ^ value) *% fnv_prime;
    }
    return hash;
}

/// On the pinned seed, one of a workload's values must equal its pinned value; any other
/// seed passes. `what` names the value in the mismatch line ("trace" or "counts").
fn checkPinned(seed: u64, workload: []const u8, what: []const u8, value: u64, expected: u64) SimError!void {
    // A run that folded nothing leaves the offset: it did nothing worth pinning.
    assert(value != fnv_offset);
    if (seed != pinned_seed or value == expected) return;
    std.debug.print("sim: seed={d} {s} {s}={x:0>16} but pinned={x:0>16}\n", .{ seed, workload, what, value, expected });
    return error.TraceChanged;
}

const Run = struct {
    sim: Sim,
    table: *connections.Table,
    /// Sends in flight on each peer, as the table should count them.
    sends: [peers]u32,
    /// Statements in flight: with the sends, every operation the simulator holds.
    executes: u32,
    next_id: io.OperationId,
    completed: u64,
    queue_full: u32,
    outstanding: [outstanding_window]bool,
};

fn windowIndex(id: io.OperationId) u32 {
    const index: u32 = @intCast(id % outstanding_window);
    assert(index < outstanding_window);
    assert(index == id % outstanding_window);
    return index;
}

/// Even ids are sends, odd ids are statements, so each completion's kind can be checked.
fn submitPair(run: *Run) SimError!void {
    assert(run.next_id % 2 == 0);
    const before = run.sim.submitted;
    const peer: io.PeerId = @intCast((run.next_id / 2) % peers);
    const pair = [2]io.Submission{
        .{ .id = run.next_id, .operation = .{ .send = .{ .peer = peer, .bytes = message } } },
        .{ .id = run.next_id + 1, .operation = .{ .execute = .{ .statement = "select 1" } } },
    };
    for (pair) |submission| {
        const entry = &run.outstanding[windowIndex(submission.id)];
        if (entry.*) return error.InvariantBroken; // The window is too small.
        run.sim.submit(submission) catch |err| switch (err) {
            error.QueueFull, error.SlotsKeptForAccepts => {
                run.queue_full += 1; // Counted; the operation never completes.
                continue;
            },
            // Only an accept waits after Backpressure, and this workload submits none.
            error.AcceptTooSoon, error.CancelsFull => return error.InvariantBroken,
        };
        entry.* = true;
        switch (submission.operation) {
            .send => try sendCounted(run, peer),
            .execute => run.executes += 1,
            .accept, .receive, .cancel, .connect => unreachable, // The pair above holds a send and a statement.
        }
    }
    try checkSendsCounted(run);
    run.next_id += 2;
    assert(run.sim.submitted <= before + 2);
}

/// A send to `peer` was just submitted: the table counts it, and refuses to release the
/// entry, changing nothing.
fn sendCounted(run: *Run, peer: io.PeerId) SimError!void {
    const index: u32 = @intCast(peer);
    run.sends[index] += 1;
    // A peer never holds more sends than the simulator has slots.
    assert(run.sends[index] <= constants.io_operations_in_flight_max);
    // Closing first, as the state machine is before a release, so only the send can hold
    // the release back.
    if (run.table.get(peer).state != .closing) run.table.setState(peer, .closing);
    const before = run.table.get(peer).*;
    if (before.sends_in_flight == 0) return error.InvariantBroken;
    if (run.table.release(peer)) |_| {
        return error.InvariantBroken; // Released with a send in flight.
    } else |err| switch (err) {
        error.OperationsInFlight => {},
    }
    if (!std.meta.eql(before, run.table.get(peer).*)) return error.InvariantBroken;
    if (run.table.count() != peers) return error.InvariantBroken;
}

/// Each peer's sends in flight, as the table counts them, match the run's own count, and
/// together they are every send the simulator holds.
fn checkSendsCounted(run: *const Run) SimError!void {
    var counted: u64 = 0;
    for (run.sends, 0..) |expected, index| {
        const peer: io.PeerId = @intCast(index);
        if (run.table.get(peer).sends_in_flight != expected) return error.InvariantBroken;
        counted += expected;
    }
    // The sends counted and the statements are every operation in flight, exactly.
    if (counted + run.executes != run.sim.in_flight) return error.InvariantBroken;
}

fn checkCompletion(run: *Run, completion: io.Completion) SimError!void {
    assert(run.next_id > 0);
    assert(run.completed <= run.sim.completed);
    if (completion.id >= run.next_id) return error.InvariantBroken;
    // Exactly once: the id must be in flight, and is in flight no longer.
    const entry = &run.outstanding[windowIndex(completion.id)];
    if (!entry.*) return error.InvariantBroken;
    entry.* = false;

    const expected: io.Kind = if (completion.id % 2 == 0) .send else .execute;
    if (@as(io.Kind, completion.result) != expected) return error.InvariantBroken;
    switch (completion.result) {
        .send => |sent| {
            // Even id 2n went to peer n % peers; its send is no longer counted there.
            const index: u32 = @intCast((completion.id / 2) % peers);
            if (run.sends[index] == 0) return error.InvariantBroken;
            run.sends[index] -= 1;
            const bytes = sent catch |err| switch (err) {
                error.PeerDown, error.Backpressure => return, // Counted in sim.faults.
                error.Canceled => return error.InvariantBroken, // Nothing here cancels.
            };
            // A short send is allowed; a real component would send the rest.
            if (bytes == 0 or bytes > message.len) return error.InvariantBroken;
        },
        .execute => |executed| {
            if (run.executes == 0) return error.InvariantBroken;
            run.executes -= 1;
            executed catch |err| switch (err) {
                error.Unavailable, error.Timeout => {}, // Counted in sim.faults.
            };
        },
        // This workload submits no accepts, receives, cancels or connects; the kind check above
        // already refused one.
        .accept, .receive, .cancel, .connect => return error.InvariantBroken,
    }
}

/// Takes every completion that is due, checking each one.
fn drain(run: *Run) SimError!void {
    assert(run.completed == run.sim.completed);
    var completions: [completions_batch]io.Completion = undefined;
    const batches_max = constants.io_operations_in_flight_max / completions_batch + 1;
    var batches: u32 = 0;
    while (batches < batches_max) : (batches += 1) {
        const count = run.sim.poll(&completions);
        for (completions[0..count]) |completion| try checkCompletion(run, completion);
        run.completed += count;
        if (count < completions_batch) break;
    }
    // Every in-flight operation fits in batches_max full batches, so the loop always breaks.
    if (batches == batches_max) return error.InvariantBroken;
    if (run.completed != run.sim.completed) return error.InvariantBroken;
    if (run.sim.completed + run.sim.in_flight != run.sim.submitted) return error.InvariantBroken;
    try checkSendsCounted(run);
}

fn step(run: *Run, submitting: bool) SimError!void {
    assert(run.sim.ticks < constants.sim_ticks_max);
    const before = run.sim.now();
    if (submitting) try submitPair(run);
    var nonce: [24]u8 = undefined;
    run.sim.randomBytes(&nonce) catch |err| switch (err) {
        error.RandomUnavailable => return error.InvariantBroken, // The simulator never fails.
    };
    run.sim.tick();
    if (run.sim.now() <= before) return error.InvariantBroken;
    try drain(run);
    assert(run.sim.faults.total() <= run.sim.completed);
}

/// After the run: everything arrived, and every fault kind and a short send happened.
fn checkEnd(run: *const Run) SimError!void {
    assert(run.sim.ticks == constants.sim_ticks_max);
    assert(run.completed == run.sim.completed);
    if (run.sim.in_flight != 0) return error.InvariantBroken;
    for (run.outstanding) |entry| if (entry) return error.InvariantBroken;
    const faults = run.sim.faults;
    if (faults.peer_down == 0 or faults.backpressure == 0) return error.InvariantBroken;
    if (faults.unavailable == 0 or faults.timeout == 0) return error.InvariantBroken;
    if (run.sim.short_sends == 0) return error.InvariantBroken;
    // Every send has arrived, so no entry counts one, and each releases.
    for (run.sends) |sends| if (sends != 0) return error.InvariantBroken;
    try checkSendsCounted(run);
    var index: u32 = 0;
    while (index < peers) : (index += 1) {
        if (run.table.get(@intCast(index)).state != .closing) run.table.setState(@intCast(index), .closing);
        _ = run.table.release(@intCast(index)) catch |err| switch (err) {
            error.OperationsInFlight => return error.InvariantBroken,
        };
    }
    if (run.table.count() != 0) return error.InvariantBroken;
}

pub fn main() SimError!void {
    const first: u64 = build_options.seed;
    const seeds: u32 = build_options.seeds;
    comptime assert(seeds >= 1);
    comptime assert(fault_percent <= constants.sim_fault_percent_max);
    comptime assert(2 * drain_ticks < outstanding_window);
    if (seeds > 1) std.debug.print("sim: {d} seeds from {d}\n", .{ seeds, first });
    var index: u32 = 0;
    while (index < seeds) : (index += 1) {
        const seed = first +% index;
        runSeed(seed) catch |err| {
            if (seeds > 1) std.debug.print("sim: seed={d} failed; replay with: zig build sim -Dseed={d}\n", .{ seed, seed });
            return err;
        };
    }
    assert(index == seeds);
}

/// Every workload on one seed, in turn; the first to fail stops the run.
fn runSeed(seed: u64) SimError!void {
    assert(build_options.seeds >= 1);
    assert(seed -% build_options.seed < build_options.seeds);
    // Each workload runs and prints in turn; the first to fail stops the run.
    try runSends(seed);
    try runConnections(seed);
    try runAccepts(seed);
    try runDrops(seed);
    try runReceives(seed);
    try runPgQueries(seed);
    try runPgMigrations(seed);
    try runValkeyCommands(seed);
    try runSessions(seed);
    try runSsoKeys(seed);
    try runValkeyLoop(seed);
    try runLogin(seed);
    try runPgLoop(seed);
    try runEsiQueue(seed);
    try runEsiLimits(seed);
    try runEsiPages(seed);
    try runAffiliation(seed);
    try runNames(seed);
    try runSde(seed);
    try runIndustry(seed);
    try runBook(seed);
    try runTimeInGame(seed);
    try runContactKeys(seed);
    try runGrants(seed);
    try runCharacterReads(seed);
    try runAlerts(seed);
    try runPlanetAlerts(seed);
    try runContractAlerts(seed);
    try runProjectAlerts(seed);
    try runIndustryAlerts(seed);
    try runDenAlerts(seed);
    try runStockpileAlerts(seed);
    try runAlertMail(seed);
    try runAlertHooks(seed);
}

/// Runs the placeholder send workload above on its own table and prints what it did.
fn runSends(seed: u64) SimError!void {
    // The peers' table, allocated at startup within exactly its own bytes. A fresh table
    // hands out entry 0 first, under generation 0, so peer n is entry n.
    const budget: u64 = @as(u64, peers) * connections.entry_bytes;
    var startup = cc.StartupAllocator.init(std.heap.page_allocator, budget);
    const gpa = startup.allocator();
    var peer_table = connections.Table.init(gpa, peers) catch return error.InvariantBroken;
    startup.finishStartup();
    var acquired: u32 = 0;
    while (acquired < peers) : (acquired += 1) {
        const peer = peer_table.acquire(@intCast(acquired)) catch return error.InvariantBroken;
        if (peer != acquired) return error.InvariantBroken;
    }
    var run: Run = .{
        .sim = .init(seed, fault_percent),
        .table = &peer_table,
        .sends = @splat(0),
        .executes = 0,
        .next_id = 0,
        .completed = 0,
        .queue_full = 0,
        .outstanding = @splat(false),
    };
    run.sim.attachTable(&peer_table);

    var tick: u32 = 0;
    while (tick < constants.sim_ticks_max) : (tick += 1) {
        step(&run, tick < workload_ticks) catch |err| {
            std.debug.print("sim: seed={d} failed at tick {d}\n", .{ seed, tick });
            return err;
        };
    }
    checkEnd(&run) catch |err| {
        std.debug.print("sim: seed={d} failed after the last tick\n", .{seed});
        return err;
    };
    startup.beginShutdown();
    peer_table.deinit(gpa);
    if (startup.bytes_live != 0) return error.InvariantBroken;
    const sim = &run.sim;
    const faults = sim.faults;
    std.debug.print("sim: seed={d} ticks={d} completed={d}\n", .{ seed, sim.ticks, sim.completed });
    std.debug.print("sim: short_sends={d} queue_full={d}\n", .{ sim.short_sends, run.queue_full });
    std.debug.print("sim: peer_down={d} backpressure={d}\n", .{ faults.peer_down, faults.backpressure });
    const counts = digest(.{
        .completed = sim.completed,
        .short_sends = sim.short_sends,
        .queue_full = run.queue_full,
        .faults = digest(faults),
    });
    try checkPinned(seed, "sends", "counts", counts, pinned.sends_counts);
    std.debug.print("sim: unavailable={d} timeout={d} ok\n", .{ faults.unavailable, faults.timeout });
}

/// Runs the connection-table workload (sim/connections.zig) and prints what it did.
fn runConnections(seed: u64) SimError!void {
    const table = connection_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the connection-table workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: connections arrivals={d} accepted={d} refused={d}\n", .{ table.arrivals, table.accepted, table.refused });
    std.debug.print("sim: connections departures={d} reused={d} peak={d}\n", .{ table.departures, table.reused, table.peak });
    try checkPinned(seed, "connections", "trace", table.trace, pinned.connections.trace);
    try checkPinned(seed, "connections", "counts", digest(table), pinned.connections.counts);
    std.debug.print("sim: connections trace={x:0>16} ok\n", .{table.trace});
}

/// Runs the accept workload (sim/accepts.zig) and prints what it did.
fn runAccepts(seed: u64) SimError!void {
    const accepts = accept_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the accept workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: accepts submitted={d} accepted={d} refused={d}\n", .{ accepts.submitted, accepts.accepted, accepts.refused });
    std.debug.print("sim: accepts peer_down={d} backpressure={d} too_soon={d} strangers={d}\n", .{
        accepts.peer_down, accepts.backpressure, accepts.too_soon, accepts.strangers,
    });
    std.debug.print("sim: accepts departures={d}\n", .{accepts.departures});
    try checkPinned(seed, "accepts", "trace", accepts.trace, pinned.accepts.trace);
    try checkPinned(seed, "accepts", "counts", digest(accepts), pinned.accepts.counts);
    std.debug.print("sim: accepts trace={x:0>16} ok\n", .{accepts.trace});
}

/// Runs the drop workload (sim/drops.zig) and prints what it did.
fn runDrops(seed: u64) SimError!void {
    const drops = drop_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the drop workload\n", .{seed});
        return err;
    };
    // Only a drop that worked leaves a connection closing, the run settles only once no
    // connection is closing, and a closing connection's one way out is a reconnect: so
    // every drop that worked ends in exactly one reconnect.
    if (drops.reconnects != drops.drops_worked) {
        std.debug.print("sim: seed={d} drops worked={d} but reconnects={d}\n", .{ seed, drops.drops_worked, drops.reconnects });
        return error.InvariantBroken;
    }
    std.debug.print("sim: drops sends={d} stuck_first={d} stuck_behind={d} after_drop={d} refused_share={d}\n", .{ drops.sends, drops.stuck_first, drops.stuck_behind, drops.after_drop, drops.refused_share });
    std.debug.print("sim: drops pending_ended={d} pending_kept={d} redrops={d}\n", .{ drops.pending_ended, drops.pending_kept, drops.redrops });
    std.debug.print("sim: drops deadline={d} closes={d} worked={d} failed={d} exhausted={d}\n", .{ drops.deadline_drops, drops.closes, drops.drops_worked, drops.drops_failed, drops.exhausted });
    std.debug.print("sim: drops reconnects={d} accepts={d} peer_down={d}\n", .{ drops.reconnects, drops.accepts, drops.peer_down });
    try checkPinned(seed, "drops", "trace", drops.trace, pinned.drops.trace);
    try checkPinned(seed, "drops", "counts", digest(drops), pinned.drops.counts);
    std.debug.print("sim: drops trace={x:0>16} ok\n", .{drops.trace});
}

/// Runs the Postgres query workload (sim/pg_queries.zig) and prints what it did.
fn runPgQueries(seed: u64) SimError!void {
    const queries = pg_query_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the Postgres query workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: pg logins={d} login_timeouts={d} queries={d} refused={d} ticks={d}\n", .{ queries.logins, queries.login_timeouts, queries.queries, queries.refused, queries.ticks });
    std.debug.print("sim: pg completed={d} server_errors={d} timeouts={d} rows={d} bytes={d}\n", .{ queries.completed, queries.server_errors, queries.timeouts, queries.rows, queries.bytes });
    std.debug.print("sim: pg left_in_transaction={d}\n", .{queries.left_in_transaction});
    assert(queries.completed + queries.server_errors + queries.timeouts == queries.queries);
    assert(queries.logins >= 1);
    try checkPinned(seed, "pg", "trace", queries.trace, pinned.pg_queries.trace);
    try checkPinned(seed, "pg", "counts", digest(queries), pinned.pg_queries.counts);
    std.debug.print("sim: pg trace={x:0>16} ok\n", .{queries.trace});
}

/// Runs the Postgres migration workload (sim/pg_migrations.zig) and prints what it did.
fn runPgMigrations(seed: u64) SimError!void {
    const m = pg_migration_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the Postgres migration workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: migrations boots={d} older_boots={d} edited_boots={d} migrated={d} newer_refused={d} changed_refused={d}\n", .{
        m.boots, m.older_boots, m.edited_boots, m.migrated, m.newer_refused, m.changed_refused,
    });
    std.debug.print("sim: migrations steps_sent={d} committed={d} refused={d} lost_before={d} lost_after={d} lost_other={d} denied={d} bytes={d}\n", .{ m.steps_sent, m.committed, m.refused, m.lost_before, m.lost_after, m.lost_other, m.denied, m.bytes });
    assert(m.committed + m.refused + m.lost_before == m.steps_sent);
    assert(m.older_boots < m.boots);
    // The pinned seed must reach every way a boot can end.
    if (seed == pinned_seed) {
        const reached = [_]u64{ m.older_boots, m.edited_boots, m.newer_refused, m.changed_refused, m.refused, m.lost_before, m.lost_after, m.lost_other, m.denied };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "migrations", "trace", m.trace, pinned.pg_migrations.trace);
    try checkPinned(seed, "migrations", "counts", digest(m), pinned.pg_migrations.counts);
    std.debug.print("sim: migrations trace={x:0>16} ok\n", .{m.trace});
}

/// Runs the Valkey command workload (sim/valkey_commands.zig) and prints what it did.
fn runValkeyCommands(seed: u64) SimError!void {
    const valkey = valkey_command_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the Valkey command workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: valkey logins={d} login_timeouts={d} login_refused={d} commands={d} refused={d} ticks={d}\n", .{ valkey.logins, valkey.login_timeouts, valkey.login_refused, valkey.commands, valkey.refused, valkey.ticks });
    std.debug.print("sim: valkey completed={d} nulls={d} server_errors={d} timeouts={d} bytes={d}\n", .{ valkey.completed, valkey.nulls, valkey.server_errors, valkey.timeouts, valkey.bytes });
    std.debug.print("sim: valkey broken={d} pushes_short={d} pushes_exact={d} pushes_long={d}\n", .{ valkey.broken, valkey.pushes_short, valkey.pushes_exact, valkey.pushes_long });
    assert(valkey.completed + valkey.server_errors + valkey.broken + valkey.pushes_short + valkey.timeouts == valkey.commands);
    assert(valkey.logins >= 1);
    // The pinned seed must reach every path the workload draws.
    if (seed == pinned_seed) {
        const reached = [_]u64{ valkey.login_timeouts, valkey.login_refused, valkey.nulls, valkey.server_errors, valkey.broken, valkey.pushes_short, valkey.pushes_exact, valkey.pushes_long, valkey.timeouts };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "valkey", "trace", valkey.trace, pinned.valkey_commands.trace);
    try checkPinned(seed, "valkey", "counts", digest(valkey), pinned.valkey_commands.counts);
    std.debug.print("sim: valkey trace={x:0>16} ok\n", .{valkey.trace});
}

/// Runs the receive workload (sim/receives.zig) and prints what it did.
fn runReceives(seed: u64) SimError!void {
    const receives = receive_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the receive workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: receives accepts={d} reused={d} receives={d} bytes={d}\n", .{ receives.accepts, receives.reused, receives.receives, receives.bytes });
    std.debug.print("sim: receives requests={d} complete_clients={d} ended={d} sends={d}\n", .{ receives.requests, receives.complete_clients, receives.receive_ended, receives.sends });
    std.debug.print("sim: receives refused={d} retries={d} read_deadlines={d} write_deadlines={d}\n", .{ receives.refused, receives.retries, receives.read_deadlines, receives.write_deadlines });
    std.debug.print("sim: receives drops={d} exhausted={d} cancels={d} missed={d} canceled={d} releases={d}\n", .{ receives.drops, receives.exhausted, receives.cancels, receives.cancels_missed, receives.canceled, receives.releases });
    assert(receives.releases == receives.accepts);
    assert(receives.requests >= receives.complete_clients);
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ receives.exhausted, receives.cancels, receives.canceled, receives.cancels_missed };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "receives", "trace", receives.trace, pinned.receives.trace);
    try checkPinned(seed, "receives", "counts", digest(receives), pinned.receives.counts);
    std.debug.print("sim: receives trace={x:0>16} ok\n", .{receives.trace});
}

/// Runs the session workload (sim/sessions.zig) and prints what it did.
fn runSessions(seed: u64) SimError!void {
    const sessions = session_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the session workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: sessions logins={d} callbacks={d} sessions={d} unknown={d} races={d} states_invalid={d} unbound={d}\n", .{ sessions.logins, sessions.callbacks, sessions.sessions, sessions.unknown, sessions.races, sessions.states_invalid, sessions.unbound });
    std.debug.print("sim: sessions requests={d} found={d} absent={d} forged={d} logouts={d} ended={d}\n", .{ sessions.requests, sessions.found, sessions.absent, sessions.forged, sessions.logouts, sessions.ended });
    std.debug.print("sim: sessions refused={d} foreign={d}\n", .{ sessions.refused, sessions.foreign });
    assert(sessions.found + sessions.absent + sessions.forged <= sessions.requests);
    assert(sessions.sessions <= sessions.callbacks);
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ sessions.sessions, sessions.unknown, sessions.races, sessions.unbound, sessions.found, sessions.absent, sessions.forged, sessions.ended, sessions.refused, sessions.foreign };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "sessions", "trace", sessions.trace, pinned.sessions.trace);
    try checkPinned(seed, "sessions", "counts", digest(sessions), pinned.sessions.counts);
    std.debug.print("sim: sessions trace={x:0>16} ok\n", .{sessions.trace});
}

/// Runs the signing key workload (sim/sso_keys.zig) and prints what it did.
fn runSsoKeys(seed: u64) SimError!void {
    const k = sso_key_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the signing key workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: keys fetches={d} loads={d} fetch_failed={d} refused={d} chunked={d} outages={d} rotated_both={d}\n", .{ k.fetches, k.loads, k.fetch_failed, k.refused, k.chunked, k.outages, k.rotated_both });
    std.debug.print("sim: keys checks={d} verified={d} unavailable={d} unknown={d} requests={d} pool_full={d} done={d}\n", .{ k.checks, k.verified, k.unavailable, k.unknown, k.requests, k.pool_full, k.done });
    assert(k.loads + k.fetch_failed + k.refused <= k.fetches);
    assert(k.done <= k.requests);
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ k.fetch_failed, k.refused, k.chunked, k.outages, k.unavailable, k.unknown, k.pool_full, k.done };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
        if (k.loads < 2) return error.InvariantBroken;
    }
    try checkPinned(seed, "keys", "trace", k.trace, pinned.sso_keys.trace);
    try checkPinned(seed, "keys", "counts", digest(k), pinned.sso_keys.counts);
    std.debug.print("sim: keys trace={x:0>16} ok\n", .{k.trace});
}

/// Runs the Valkey loop workload (sim/valkey_loop.zig) and prints what it did.
fn runValkeyLoop(seed: u64) SimError!void {
    const v = valkey_loop_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the Valkey loop workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: valkey loop jobs={d} results={d} unavailable={d} timeouts={d} lost={d} gets_hit={d} ticks={d}\n", .{ v.jobs, v.results, v.unavailable, v.timeouts, v.lost, v.gets_hit, v.ticks });
    std.debug.print("sim: valkey loop connects={d} refused={d} silent={d} logins={d} crashes={d} drops_failed={d} cancels={d} accepts_refused={d}\n", .{ v.connects, v.connects_refused, v.connects_silent, v.logins, v.crashes, v.drops_failed, v.cancels, v.accepts_refused });
    assert(v.results + v.unavailable + v.timeouts + v.lost == v.jobs);
    assert(v.crashes == 5);
    try checkPinned(seed, "valkey loop", "trace", v.trace, pinned.valkey_loop.trace);
    try checkPinned(seed, "valkey loop", "counts", digest(v), pinned.valkey_loop.counts);
    std.debug.print("sim: valkey loop trace={x:0>16} ok\n", .{v.trace});
}

/// Runs the login workload (sim/login.zig) and prints what it did.
fn runLogin(seed: u64) SimError!void {
    const l = login_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the login workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: login pilots={d} redirects={d} sessions={d} refused={d} unavailable={d} forged={d} replays={d}\n", .{ l.pilots, l.redirects, l.sessions, l.refused, l.unavailable, l.forged, l.replays });
    std.debug.print("sim: login sso_outages={d} valkey_crashes={d} postgres_restarts={d} timed_out={d} ticks={d}\n", .{
        l.sso_outages, l.valkey_crashes, l.postgres_restarts, l.timed_out, l.ticks,
    });
    assert(l.sessions <= l.redirects and l.redirects <= l.pilots);
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ l.sessions, l.refused, l.unavailable, l.forged, l.replays, l.sso_outages, l.valkey_crashes, l.postgres_restarts };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "login", "trace", l.trace, pinned.login.trace);
    try checkPinned(seed, "login", "counts", digest(l), pinned.login.counts);
    std.debug.print("sim: login trace={x:0>16} ok\n", .{l.trace});
}

/// Runs the Postgres loop workload (sim/pg_loop.zig) and prints what it did.
fn runPgLoop(seed: u64) SimError!void {
    const p = pg_loop_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the Postgres loop workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: pg loop jobs={d} done={d} unavailable={d} timeouts={d} lost={d} ticks={d}\n", .{ p.jobs, p.done, p.unavailable, p.timeouts, p.lost, p.ticks });
    std.debug.print("sim: pg loop connects={d} refused={d} silent={d} logins={d} queries={d} crashes={d} drops_failed={d} cancels={d}\n", .{ p.connects, p.connects_refused, p.connects_silent, p.logins, p.queries, p.crashes, p.drops_failed, p.cancels });
    assert(p.done + p.unavailable + p.timeouts + p.lost == p.jobs);
    assert(p.crashes == 5);
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ p.done, p.unavailable, p.timeouts, p.lost, p.connects_refused, p.connects_silent, p.drops_failed, p.cancels };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "pg loop", "trace", p.trace, pinned.pg_loop.trace);
    try checkPinned(seed, "pg loop", "counts", digest(p), pinned.pg_loop.counts);
    std.debug.print("sim: pg loop trace={x:0>16} ok\n", .{p.trace});
}

/// Runs the affiliation sweep workload (sim/affiliation.zig) and prints what it did.
fn runAffiliation(seed: u64) SimError!void {
    const a = affiliation_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the affiliation workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: affiliation links={d} removals={d} changes={d} requests={d} 200={d} refused={d} 503={d} lost={d}\n", .{ a.links, a.removals, a.changes, a.requests, a.answered_200, a.refused, a.unavailable, a.lost });
    std.debug.print("sim: affiliation stored={d} postponed={d} cut short={d} failures={d} store failures={d} restarts={d} committed={d} stores of removed={d} calms={d} calm due max={d}\n", .{ a.stored, a.postponed, a.cut_short, a.failures, a.store_failures, a.restarts, a.restarts_committed, a.stores_of_removed, a.calms_checked, a.calm_due_max });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ a.removals, a.changes, a.refused, a.unavailable, a.lost, a.postponed, a.store_failures, a.restarts, a.restarts_committed, a.calms_checked };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "affiliation", "trace", a.trace, pinned.affiliation.trace);
    try checkPinned(seed, "affiliation", "counts", digest(a), pinned.affiliation.counts);
    std.debug.print("sim: affiliation trace={x:0>16} ok\n", .{a.trace});
}

/// Runs the name sweep workload (sim/names.zig) and prints what it did.
fn runNames(seed: u64) SimError!void {
    const n = names_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the name workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: names uses={d} unuses={d} renames={d} requests={d} 200={d} refused={d} 503={d} lost={d}\n", .{ n.uses, n.unuses, n.renames, n.requests, n.answered_200, n.refused, n.unavailable, n.lost });
    std.debug.print("sim: names stored={d} postponed={d} rereads={d} skips={d} cut short={d} failures={d} store failures={d} restarts={d} committed={d} calms={d} calm due max={d}\n", .{ n.stored, n.postponed, n.rereads, n.skips, n.cut_short, n.failures, n.store_failures, n.restarts, n.restarts_committed, n.calms_checked, n.calm_due_max });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ n.unuses, n.renames, n.refused, n.unavailable, n.lost, n.postponed, n.store_failures, n.restarts, n.restarts_committed, n.calms_checked, n.rereads };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "names", "trace", n.trace, pinned.names.trace);
    try checkPinned(seed, "names", "counts", digest(n), pinned.names.counts);
    std.debug.print("sim: names trace={x:0>16} ok\n", .{n.trace});
}

/// Runs the alerts sweep workload (sim/alerts.zig) and prints what it did.
fn runAlerts(seed: u64) SimError!void {
    const a = alerts_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the alerts workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: alerts claims={d} failed={d} claimed={d} judged={d} stale={d} stored={d} read failures={d} refused={d} dropped={d}\n", .{ a.claims, a.claim_failures, a.claimed, a.judged, a.stale, a.reads_stored, a.reads_failed, a.reads_refused, a.reads_dropped });
    std.debug.print("sim: alerts ending={d} stopped={d} forgotten={d} changes={d} queues={d} restarts={d} committed={d} calms={d}\n", .{ a.told_ending, a.told_stopped, a.forgotten, a.changes, a.queue_changes, a.restarts, a.restarts_committed, a.calms_checked });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ a.claim_failures, a.stale, a.reads_failed, a.reads_refused, a.reads_dropped, a.told_ending, a.told_stopped, a.forgotten, a.restarts, a.restarts_committed, a.calms_checked, a.online_started };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "alerts", "trace", a.trace, pinned.alerts.trace);
    try checkPinned(seed, "alerts", "counts", digest(a), pinned.alerts.counts);
    std.debug.print("sim: alerts trace={x:0>16} ok\n", .{a.trace});
}

/// Runs the planet extractor alerts' workload (sim/planet_alerts.zig) and prints what it did.
fn runPlanetAlerts(seed: u64) SimError!void {
    const a = planet_alerts_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the planet alerts workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: planet alerts claims={d} failed={d} claimed={d} judged={d} stale={d} stored={d} read failures={d} refused={d} dropped={d}\n", .{ a.claims, a.claim_failures, a.claimed, a.judged, a.stale, a.reads_stored, a.reads_failed, a.reads_refused, a.reads_dropped });
    std.debug.print("sim: planet alerts ending={d} stopped={d} restarted={d} vanished={d} forgotten={d} changes={d} restarts={d} committed={d} calms={d}\n", .{ a.told_ending, a.told_stopped, a.restarted, a.vanished, a.forgotten, a.changes, a.restarts, a.restarts_committed, a.calms_checked });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ a.claim_failures, a.stale, a.reads_failed, a.reads_refused, a.reads_dropped, a.told_ending, a.told_stopped, a.restarted, a.vanished, a.forgotten, a.restarts, a.restarts_committed, a.calms_checked, a.online_started };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "planet alerts", "trace", a.trace, pinned.planet_alerts.trace);
    try checkPinned(seed, "planet alerts", "counts", digest(a), pinned.planet_alerts.counts);
    std.debug.print("sim: planet alerts trace={x:0>16} ok\n", .{a.trace});
}

/// Runs the project alerts' workload (sim/project_alerts.zig) and prints what it did.
fn runProjectAlerts(seed: u64) SimError!void {
    const a = project_alerts_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the project alerts workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: project alerts reads={d} switched={d} stopped={d} gone={d} esi_down={d} restarts={d} too_many={d} abandoned={d} details={d} ends_moved={d}\n", .{ a.reads, a.switched, a.stopped, a.gone, a.esi_down, a.restarts, a.too_many, a.abandoned, a.details, a.ends_moved });
    std.debug.print("sim: project alerts moves={d} unticks={d} judged={d} noted={d} told={d} ending={d}\n", .{ a.moves, a.unticks, a.judged, a.noted, a.told, a.told_ending });
    try checkPinned(seed, "project alerts", "trace", a.trace, pinned.project_alerts.trace);
    try checkPinned(seed, "project alerts", "counts", digest(a), pinned.project_alerts.counts);
    std.debug.print("sim: project alerts trace={x:0>16} ok\n", .{a.trace});
}

/// Runs the mercenary den alerts' workload (sim/den_alerts.zig) and prints what it did.
fn runDenAlerts(seed: u64) SimError!void {
    const a = den_alerts_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the mercenary den alerts workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: den alerts judged={d} stale={d} noted={d} reinforced={d} disabled={d} gone={d} operations={d} whole={d} half={d} failed={d} refused={d} restarts={d}\n", .{ a.judged, a.stale, a.noted, a.reinforced, a.disabled, a.gone, a.operations, a.reads_whole, a.reads_half, a.reads_failed, a.reads_refused, a.restarts });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ a.claim_failures, a.stale, a.reads_failed, a.reads_refused, a.reads_dropped, a.reads_half, a.refused_judged, a.noted, a.reinforced, a.disabled, a.gone, a.operations, a.restarts, a.restarts_committed, a.calms_checked, a.online_started };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "den alerts", "trace", a.trace, pinned.den_alerts.trace);
    try checkPinned(seed, "den alerts", "counts", digest(a), pinned.den_alerts.counts);
    std.debug.print("sim: den alerts trace={x:0>16} ok\n", .{a.trace});
}

/// Runs the stockpile alerts' workload (sim/stockpile_alerts.zig) and prints what it did.
fn runStockpileAlerts(seed: u64) SimError!void {
    const a = stockpile_alerts_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the stockpile alerts workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: stockpile alerts judged={d} piles={d} waiting={d} alerts={d} several={d} told={d} full_again={d}\n", .{ a.judged, a.piles_judged, a.piles_waiting, a.alerts, a.alerts_of_several, a.things_told, a.things_full_again });
    std.debug.print("sim: stockpile alerts whole={d} partial={d} failed={d} refused={d} dropped={d} edits={d} restarts={d} committed={d} calms={d}\n", .{ a.reads_whole, a.reads_partial, a.reads_failed, a.reads_refused, a.reads_dropped, a.edits, a.restarts, a.restarts_committed, a.calms_checked });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ a.claim_failures, a.piles_waiting, a.alerts_of_several, a.things_full_again, a.reads_partial, a.reads_failed, a.reads_refused, a.reads_dropped, a.edits, a.restarts, a.restarts_committed, a.calms_checked };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "stockpile alerts", "trace", a.trace, pinned.stockpile_alerts.trace);
    try checkPinned(seed, "stockpile alerts", "counts", digest(a), pinned.stockpile_alerts.counts);
    std.debug.print("sim: stockpile alerts trace={x:0>16} ok\n", .{a.trace});
}

/// Runs the industry job alerts' workload (sim/industry_alerts.zig) and prints what it did.
fn runIndustryAlerts(seed: u64) SimError!void {
    const a = industry_alerts_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the industry job alerts workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: industry alerts judged={d} stale={d} noted={d} alerts={d} jobs={d} held={d} started={d} paused={d} delivered={d} delivered_before_judging={d}\n", .{ a.judged, a.stale, a.noted, a.alerts, a.jobs_told, a.held, a.started, a.paused, a.delivered, a.delivered_before_judging });
    std.debug.print("sim: industry alerts forgotten={d} changes={d} restarts={d} committed={d} calms={d}\n", .{ a.forgotten, a.changes, a.restarts, a.restarts_committed, a.calms_checked });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ a.claim_failures, a.stale, a.reads_failed, a.reads_refused, a.reads_dropped, a.refused_judged, a.noted, a.alerts, a.held, a.paused, a.delivered, a.delivered_before_judging, a.forgotten, a.restarts, a.restarts_committed, a.calms_checked, a.online_started };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "industry alerts", "trace", a.trace, pinned.industry_alerts.trace);
    try checkPinned(seed, "industry alerts", "counts", digest(a), pinned.industry_alerts.counts);
    std.debug.print("sim: industry alerts trace={x:0>16} ok\n", .{a.trace});
}

/// Runs the contract alerts' workload (sim/contract_alerts.zig) and prints what it did.
fn runContractAlerts(seed: u64) SimError!void {
    const a = contract_alerts_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the contract alerts workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: contract alerts reads={d} switched={d} stopped={d} gone={d} esi_down={d} changed={d} too_many={d} abandoned={d}\n", .{ a.reads, a.switched, a.stopped, a.gone, a.esi_down, a.pages_changed, a.too_many, a.abandoned });
    std.debug.print("sim: contract alerts moves={d} unticks={d} judged={d} noted={d} told={d} own={d} corp={d}\n", .{ a.moves, a.unticks, a.judged, a.noted, a.told, a.told_own, a.told_corp });
    try checkPinned(seed, "contract alerts", "trace", a.trace, pinned.contract_alerts.trace);
    try checkPinned(seed, "contract alerts", "counts", digest(a), pinned.contract_alerts.counts);
    std.debug.print("sim: contract alerts trace={x:0>16} ok\n", .{a.trace});
}

/// Runs the static data workload (sim/sde.zig) and prints what it did.
fn runSde(seed: u64) SimError!void {
    const s = sde_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the static data workload\n", .{seed});
        return switch (err) {
            error.InvariantBroken => error.InvariantBroken,
            error.OutOfBounds => error.InvariantBroken,
        };
    };
    std.debug.print("sim: sde releases={d} blueprints alone={d} looks={d} unchanged={d} loaded={d} host down={d} cut={d} bad={d} store failures={d} failures={d} restarts={d} committed={d} checks={d}\n", .{
        s.releases, s.blueprints_alone, s.looks, s.unchanged, s.tables_loaded, s.host_down, s.cut, s.bad_record, s.store_failures, s.failures, s.restarts, s.restarts_committed, s.checks,
    });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ s.releases, s.blueprints_alone, s.unchanged, s.tables_loaded, s.host_down, s.cut, s.bad_record, s.store_failures, s.restarts, s.restarts_committed };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "sde", "trace", s.trace, pinned.sde.trace);
    try checkPinned(seed, "sde", "counts", digest(s), pinned.sde.counts);
    std.debug.print("sim: sde trace={x:0>16} ok\n", .{s.trace});
}

/// Runs the price read workload (sim/industry.zig) and prints what it did.
fn runIndustry(seed: u64) SimError!void {
    const s = industry_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the price read workload\n", .{seed});
        return switch (err) {
            error.InvariantBroken => error.InvariantBroken,
            error.OutOfBounds => error.InvariantBroken,
        };
    };
    std.debug.print("sim: industry versions={d} rounds={d} stored={d} unchanged={d} down={d} 500={d} cut={d} store failures={d} restarts={d} committed={d} checks={d}\n", .{
        s.versions, s.rounds, s.stored, s.unchanged, s.down, s.status_500, s.cut, s.store_failures, s.restarts, s.restarts_committed, s.checks,
    });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ s.versions, s.stored, s.unchanged, s.down, s.status_500, s.cut, s.store_failures, s.restarts, s.restarts_committed };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "industry", "trace", s.trace, pinned.industry.trace);
    try checkPinned(seed, "industry", "counts", digest(s), pinned.industry.counts);
    std.debug.print("sim: industry trace={x:0>16} ok\n", .{s.trace});
}

fn runBook(seed: u64) SimError!void {
    const s = book_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the industry book workload\n", .{seed});
        return switch (err) {
            error.InvariantBroken => error.InvariantBroken,
            error.OutOfBounds => error.InvariantBroken,
        };
    };
    std.debug.print("sim: book releases={d} fills={d} unchanged={d} failures={d} dropped={d} bad rows={d} pages={d} while filling={d} swaps while held={d} queue full={d} checks={d}\n", .{
        s.releases, s.fills, s.unchanged, s.failures, s.dropped, s.bad_rows, s.pages, s.pages_while_filling, s.swaps_while_held, s.queue_full, s.checks,
    });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ s.releases, s.fills, s.unchanged, s.failures, s.dropped, s.bad_rows, s.pages_while_filling, s.swaps_while_held, s.queue_full };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "book", "trace", s.trace, pinned.book.trace);
    try checkPinned(seed, "book", "counts", digest(s), pinned.book.counts);
    std.debug.print("sim: book trace={x:0>16} ok\n", .{s.trace});
}

/// Runs the time in game workload (sim/time_in_game.zig) and prints what it did.
fn runTimeInGame(seed: u64) SimError!void {
    const s = time_in_game_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the time in game workload\n", .{seed});
        return switch (err) {
            error.InvariantBroken => error.InvariantBroken,
            error.OutOfBounds => error.InvariantBroken,
        };
    };
    std.debug.print("sim: time in game sessions={d} reads={d} failures={d} busy={d} unknown={d} bound checks={d} credited logout={d} relog={d} disturbed={d} hour dates={d} two hour dates={d}\n", .{
        s.sessions, s.reads, s.failures, s.busy, s.unknown, s.bound_checks, s.credited_logout, s.credited_relog, s.disturbed, s.hour_dates, s.two_hour_dates,
    });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ s.failures, s.busy, s.unknown, s.credited_logout, s.credited_relog, s.disturbed, s.two_hour_dates };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "time in game", "counts", digest(s), pinned.time_in_game_counts);
}

/// Runs the alert email workload (sim/alert_mail.zig) and prints what it did.
fn runAlertMail(seed: u64) SimError!void {
    const m = alert_mail_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the alert email workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: alert mail jobs={d} picks={d} emails={d} mailed={d} changed={d} capped={d} site capped={d} dropped={d} stale={d} made={d} offs={d} failures={d} lost after={d} restarts={d}\n", .{
        m.jobs, m.picks, m.emails, m.alerts_mailed, m.changed, m.capped, m.site_capped, m.dropped, m.stale, m.made, m.choices_off, m.failures, m.lost_after, m.restarts,
    });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ m.emails, m.alerts_mailed, m.changed, m.capped, m.site_capped, m.dropped, m.choices_off, m.failures, m.lost_after, m.restarts };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "alert mail", "trace", m.trace, pinned.alert_mail.trace);
    try checkPinned(seed, "alert mail", "counts", digest(m), pinned.alert_mail.counts);
    std.debug.print("sim: alert mail trace={x:0>16} ok\n", .{m.trace});
}

/// Runs the Discord alert workload (sim/alert_hooks.zig) and prints what it did.
fn runAlertHooks(seed: u64) SimError!void {
    const h = alert_hooks_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the Discord alert workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: alert hooks jobs={d} picks={d} posts={d} tests={d} taken={d} posted={d} failed={d} limited={d} globals={d} gone={d} lost={d} changed={d} dropped={d} made={d} offs={d} webhooks={d} failures={d} restarts={d}\n", .{
        h.jobs, h.picks, h.posts, h.tests, h.alerts_taken, h.posted, h.failed, h.limited, h.globals, h.gone, h.lost, h.changed, h.dropped, h.made, h.choices_off, h.webhooks, h.failures, h.restarts,
    });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ h.posts, h.tests, h.alerts_taken, h.posted, h.failed, h.limited, h.globals, h.gone, h.lost, h.changed, h.dropped, h.choices_off, h.webhooks, h.failures, h.restarts };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "alert hooks", "trace", h.trace, pinned.alert_hooks.trace);
    try checkPinned(seed, "alert hooks", "counts", digest(h), pinned.alert_hooks.counts);
    std.debug.print("sim: alert hooks trace={x:0>16} ok\n", .{h.trace});
}

/// Runs the key-rotation workload (sim/contact_keys.zig) and prints what it did.
fn runContactKeys(seed: u64) SimError!void {
    const c = contact_keys_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the key-rotation workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: contact keys batches={d} moved={d} missed={d} sets={d} confirms={d} removes={d} failures={d} restarts={d} finished at={d}\n", .{
        c.batches, c.moved, c.writes_missed, c.sets, c.confirms, c.removes, c.failures, c.restarts, c.finished_at,
    });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ c.moved, c.writes_missed, c.sets, c.confirms, c.removes, c.failures, c.restarts, c.finishes };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "contact keys", "trace", c.trace, pinned.contact_keys.trace);
    try checkPinned(seed, "contact keys", "counts", digest(c), pinned.contact_keys.counts);
    std.debug.print("sim: contact keys trace={x:0>16} ok\n", .{c.trace});
}

/// Runs the scope-grant workload (sim/grants.zig) and prints what it did.
fn runGrants(seed: u64) SimError!void {
    const g = grants_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the scope-grant workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: grants plain={d} grants={d} refused={d} other={d} partial={d} stored={d} kept_fuller={d} concurrent={d} removed_during={d} revoked={d} choices={d} lists={d}\n", .{
        g.plain, g.grants, g.refused, g.other_character, g.partial, g.stored, g.kept_fuller, g.concurrent, g.removed_during, g.revoked, g.choices, g.lists,
    });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ g.plain, g.refused, g.other_character, g.partial, g.stored, g.kept_fuller, g.concurrent, g.removed_during, g.revoked, g.choices, g.lists };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "grants", "trace", g.trace, pinned.grants.trace);
    try checkPinned(seed, "grants", "counts", digest(g), pinned.grants.counts);
    std.debug.print("sim: grants trace={x:0>16} ok\n", .{g.trace});
}

/// Runs the character read workload (sim/character_reads.zig) and prints what it did.
fn runCharacterReads(seed: u64) SimError!void {
    const r = character_reads_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the character read workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: character_reads requests={d} full={d} asked={d} 200={d} 304={d} 403={d} 503={d} lost={d} refreshed={d} refused={d} failed={d}\n", .{
        r.requests, r.queue_full, r.asked, r.answered_200, r.answered_304, r.answered_403, r.unavailable, r.lost, r.refreshed, r.refresh_refused, r.refresh_failed,
    });
    std.debug.print("sim: character_reads stored={d} guard_stopped={d} store_failures={d} unticks={d} removals={d} grants={d} partial={d} revokes={d} restarts={d} committed={d} calms={d}\n", .{
        r.stored, r.guard_stopped, r.store_failures, r.unticks, r.removals, r.grants, r.partial_grants, r.revokes, r.restarts, r.restarts_committed, r.calms_checked,
    });
    std.debug.print("sim: character_reads claims={d} claimed={d} held={d} online_stored={d} online_unticks={d} online_checked={d}\n", .{
        r.claims, r.claimed, r.claimed_held, r.online_stored, r.online_unticks, r.online_checked,
    });
    std.debug.print("sim: character_reads inventory switched={d} stopped={d} names={d} unticks={d}\n", .{
        r.inventory_switched, r.inventory_stopped, r.inventory_names, r.inventory_unticks,
    });
    std.debug.print("sim: character_reads structures asked={d} named={d} refused={d} error_limited={d}\n", .{
        r.structures_asked, r.structures_named, r.structures_refused, r.error_limited,
    });
    // Every way a structure's answer goes came up.
    if (r.structures_named == 0 or r.structures_refused == 0 or r.error_limited == 0) return error.InvariantBroken;
    try checkPinned(seed, "character_reads", "trace", r.trace, pinned.character_reads.trace);
    try checkPinned(seed, "character_reads", "counts", digest(r), pinned.character_reads.counts);
    std.debug.print("sim: character_reads trace={x:0>16} ok\n", .{r.trace});
}

/// Runs the ESI paged-read workload (sim/esi_pages.zig) and prints what it did.
fn runEsiPages(seed: u64) SimError!void {
    const e = esi_pages_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the ESI paged-read workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: esi pages asked={d} 200={d} 304={d} errors={d} whole={d} restarts={d} stale={d}\n", .{ e.asked, e.answered_200, e.answered_304, e.answer_errors, e.reads_whole, e.restarts, e.stale });
    std.debug.print("sim: esi pages changed={d} invalid={d} failed={d} versions={d} huge={d} whole huge={d} first restarts={d} process restarts={d} bad counts={d}\n", .{ e.changed, e.invalid, e.failed, e.version_changes, e.huge_versions, e.reads_whole_huge, e.restarts_first, e.process_restarts, e.bad_counts });
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ e.answered_304, e.answer_errors, e.reads_whole, e.restarts, e.stale, e.changed, e.invalid, e.failed, e.huge_versions, e.reads_whole_huge, e.restarts_first, e.process_restarts, e.bad_counts };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "esi pages", "trace", e.trace, pinned.esi_pages.trace);
    try checkPinned(seed, "esi pages", "counts", digest(e), pinned.esi_pages.counts);
    std.debug.print("sim: esi pages trace={x:0>16} ok\n", .{e.trace});
}

/// Runs the ESI rate-limit workload (sim/esi_limits.zig) and prints what it did.
fn runEsiLimits(seed: u64) SimError!void {
    const e = esi_limits_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the ESI rate-limit workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: esi limits enqueued={d} refused_full={d} sent={d} answered={d} deadline={d} cancelled={d} retried={d} timeouts={d}\n", .{ e.enqueued, e.refused_full, e.sent, e.answered, e.deadline, e.cancelled, e.retried, e.timeouts });
    std.debug.print("sim: esi limits 503 stretches={d} missing headers={d} 429={d} 420={d} floor={d} 520={d}\n", .{ e.unavailable_stretches, e.missing_stretches, e.injected_429, e.stops_420, e.floor_stops, e.waits_520 });
    if (seed == pinned_seed) {
        // The pinned run reaches every fault.
        const reached = [_]u64{ e.refused_full, e.unavailable_stretches, e.missing_stretches, e.injected_429, e.stops_420, e.floor_stops, e.waits_520, e.timeouts, e.retried, e.deadline, e.cancelled };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "esi limits", "trace", e.trace, pinned.esi_limits.trace);
    try checkPinned(seed, "esi limits", "counts", digest(e), pinned.esi_limits.counts);
    std.debug.print("sim: esi limits trace={x:0>16} ok\n", .{e.trace});
}

/// Runs the ESI queue workload (sim/esi_queue.zig) and prints what it did.
fn runEsiQueue(seed: u64) SimError!void {
    const e = esi_queue_workload.run(seed) catch |err| {
        std.debug.print("sim: seed={d} failed in the ESI queue workload\n", .{seed});
        return err;
    };
    std.debug.print("sim: esi enqueued={d} refused_full={d} sent={d} pool_full={d} slow={d} ticks={d}\n", .{ e.enqueued, e.refused_full, e.sent, e.pool_full, e.slow_stretches, e.ticks });
    std.debug.print("sim: esi ok={d} deadline={d} error={d} cancelled={d} dropped={d}\n", .{ e.answered_ok, e.answered_deadline, e.answered_error, e.cancelled, e.dropped });
    if (e.answered_ok + e.answered_deadline + e.answered_error + e.cancelled != e.enqueued) return error.InvariantBroken;
    if (seed == pinned_seed) {
        // The pinned run reaches every outcome.
        const reached = [_]u64{ e.refused_full, e.pool_full, e.answered_ok, e.answered_deadline, e.answered_error, e.cancelled, e.dropped, e.slow_stretches };
        for (reached) |count| if (count == 0) return error.InvariantBroken;
    }
    try checkPinned(seed, "esi queue", "trace", e.trace, pinned.esi_queue.trace);
    try checkPinned(seed, "esi queue", "counts", digest(e), pinned.esi_queue.counts);
    std.debug.print("sim: esi queue trace={x:0>16} ok\n", .{e.trace});
}
