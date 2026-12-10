//! Startup-trip harness: proves `StartupAllocator` stops the process when code calls it in
//! a phase that forbids the call, before the child allocator is touched, that the
//! connection table stops it when code releases, reads or moves an entry not in use, and
//! that the real I/O type stops it when its clock steps back, when it is handed an execute,
//! when a send names a peer not in the table or reuses an id still in flight, and when it
//! is set up after startup. It also
//! proves the response writer stops the process when the body, a header name or a header
//! value shares a byte with the buffer it writes into.
//!
//! The guard is an assertion, and a tripped assertion panics, which ends the process. A
//! test block can't catch that, so `zig build test` builds this file once, in ReleaseSafe,
//! and runs it as a child process once per case in sim/startup_trip_cases.zig, with the
//! case's name as the one argument, checking each run's exit code. build.zig always builds
//! it in ReleaseSafe, the production mode, because the guard is compiled out where
//! assertions are off.
//!
//! Exit codes (42 and 0 pass for cases, 7 passes for bad argument lists; those three come
//! from the cases file):
//!   42  a trip case tripped: an assertion failed (for the allocator, before the child
//!       allocator was reached)
//!   0   a control case finished, and its call did what it should
//!   1   a panic outside the call: in setup, or in a control's checks after it
//!   2   a trip case's call returned without tripping: the check is missing
//!   3   the call panicked, but not the way its case expects: not on an assertion, or for
//!       a submitted execute, not on the real type's placeholder panic, or for a pair the
//!       state machine doesn't list, not on its panic naming that pair
//!   4   setup failed
//!   5   the call reached the child allocator before tripping: the guard came too late
//!   6   a control case's call was refused, or left the accounting or the table wrong
//!   7   the arguments name no case: not exactly one argument, or an unknown name
//!
//! A passing case prints nothing; only the failure codes say why on stderr. Zig's build
//! runner shows any stderr from a run step, even a passing one, under a "failed command"
//! line, so a passing case that printed would look like a failure in every test log.
//! build.zig checks every run's stderr, which captures it: empty for a case, the expected
//! message for a bad argument list.
//!
//! Linux only, like the server: the arguments are read with std.process.Args.Iterator.init,
//! which doesn't compile for Windows or WASI.
//!
//! What a pass proves: some assertion in `StartupAllocator` stopped the call before the
//! child allocator was reached. It can't tell which one: `fits` asserts the startup phase
//! too, so deleting only the phase check at the top of `alloc`, `resize` or `remap` still
//! trips, on the one in `fits`. Deleting both is caught.
//!
//! For the connection table, a pass proves an assertion stopped the call, not an index out
//! of bounds (exit 3). `release` and `get` also check the entry's socket, which a free entry
//! holds as -1, so a stale-socket case writes a valid-looking socket into the free entry
//! first: then only the state check can stop the call.
//!
//! For the real I/O type, the entry in use holds one end of a real socketpair, so the
//! controls' sends really go out and their completions really come back. A send to the
//! free entry is tried three ways: as it is, where its socket field of -1 can trip the
//! socket checks in `get` and `socketFor` as well as the state check; with the live
//! descriptor written back into it, where only the table's state check can stop the call
//! (without it, the call returns); and the same with every slot of the ring a send may
//! take in use, where the peer must be checked before the sends' share, or the call
//! returns SlotsKeptForAccepts instead of tripping, and again with an accept in the slot kept for
//! accepts too, where the peer must be checked before the queue, or the call returns
//! QueueFull. A send to the entry in use that reuses the first fill send's id, still in
//! flight, is tried on the same two full rings. On the whole ring both refusals apply, so
//! that case alone fails if the distinct-id check moves below either one; on the sends'
//! share alone only SlotsKeptForAccepts applies, so that case also fails if the check runs only
//! once the whole ring is full. Every real-I/O case but `real_init_running` sets up a
//! ring first; where the kernel refuses one, they fail with the setup code, never pass.
//! `real_init_running` trips before the ring is set up, so it runs either way.
//!
//! The server keeps at most `accepts_in_flight_max` accepts in flight, one, because each
//! completes holding a descriptor the open-file check counted. A second accept on the real
//! type and on the simulator alike must trip: once with only the first accept in flight,
//! where nothing else refuses it, and once with every send slot in use too, so the ring is
//! full, where the limit must be checked before the queue, or the call returns QueueFull.
//! The first case also trips on the share's own count when the accept is taken, so it pins
//! neither check alone; the second can only be stopped by the check before the queue.
//!
//! For the simulator, the table is attached as the server's loop will attach it, and each
//! case makes one send. The sends a case must refuse are the ones the real type refuses,
//! by the same table checks: the reused entry's first id (in use, but under the next
//! generation), the free entry under its current generation, and an index past the table
//! but far below the simulator's own index limit. The stale send is also tried with every
//! slot in use (a send in each slot a send may take, an accept in the slot kept back),
//! where the peer must be checked before the queue, or the call returns QueueFull instead
//! of tripping. A send on a simulator with no table attached must trip too, or a send
//! could skip every one of those checks, and so must a send whose id is
//! already in flight, both with every slot in use and with only the sends' share in use,
//! as on the real type. On the completion side, a send whose
//! entry was released under it (the harness clears the count by hand to get there) must
//! stop when it completes. The controls send to the entry in use.
//!
//! For the response writer, the buffer is cut from the middle of a larger array, so a field
//! can sit inside it, across one of its edges, right next to it, or in neither. `write`
//! checks the body and each header field before writing anything, and its copy checks
//! every source again, so a plain inside case passes as long as either check is there. The
//! `_head` case (whose body is never copied) and the `_refused` cases (which return an
//! error before the first copy) can only be stopped by the first check, so each pins one
//! assertion on its own. The copy's check has no case of its own: every source `write`
//! hands it was checked first, so through `write` it can't be the only check left.
//! As for every assertion case, a pass shows that some assertion fired during the call,
//! not which one; nothing else in `write` can fire on these inputs today.
//!
//! For the in-place writer, `writeInPlace` asserts three preconditions before anything
//! else: the body offset is at most `head_room`, at most the buffer's length, and the body
//! fits in the buffer after it. Each trip case breaks one of them by one byte and meets the
//! other two exactly at their bounds or inside them, so no other check can stop it.
//! Without the room check, a body one past the room writes and returns (exit 2); without
//! either buffer check, the slice past the buffer's end or the length subtraction stops on
//! a safety panic, not an assertion (exit 3). Two controls meet the bounds exactly (a body
//! at the room's end that ends the buffer; an empty body at the end of a buffer exactly the
//! room's size), so a check made one byte too strict trips one of them; a third sits one
//! byte inside the room and one byte short of the buffer's end, so a check tightened to
//! equality trips it.
//!
//! `writeInPlace` also asserts that no header name or value shares a byte with the buffer,
//! since a field there would change while it is copied. Four trip cases meet every bound
//! exactly and move one field into the buffer: a value over the body, a name over the
//! body, and a value from the buffer's last byte on past its end. The room's cursor never
//! sees any of these, so only the buffer-wide check for that field can stop each one;
//! without it, the call writes and returns (exit 2). A test that the field lies wholly
//! inside the buffer, rather than shares a byte with it, lets the straddling value through.
//! The fourth case puts a value in the room the head is written into; the room's cursor
//! asserts against that too, so it pins neither check alone, only both together. Two
//! controls put the value right before the buffer and right after it, so an overlap check
//! one byte too wide trips one. The cases can't see when the fields are checked, before
//! the head is written or after: the head never writes over a field that passes.
//!
//! For the connection state machine, `transition` stops the process on a pair of state and
//! event it doesn't list, with a panic that names the pair. A trip case passes only on that
//! panic, with that pair's names in it: two of the pairs (a receive on a free entry, an
//! accept on a closing one) also break `transition`'s assertion that only an accept takes a
//! free entry, so without the panic they stop on that assertion instead (exit 3); the other
//! two (a receive while writing, a refusal while reading a body) break nothing else, so
//! without the panic they return (exit 2). Two controls ask for listed pairs, one of them
//! the only pair that ends on free, and must get their exact transition back.
//!
//! Receives and cancels have cases of their own on both I/O types, in
//! sim/startup_trip_stops.zig, which says what each proves: a second receive or cancel in
//! flight, a send or a receive after a cancel, each before the queue is checked, a Canceled
//! nobody asked for, and on the simulator a receive buffer written while it is in flight.
//!
//! The table's `setState` asserts that the state machine makes the move it is asked for.
//! Three trip cases ask for moves it doesn't make on an entry in use with its head scan
//! empty, so no other check in `setState` applies: writing to reading_head, reading_head to
//! idle and closing to writing, the last two after the harness moves the idle entry to
//! reading_head or closing first. Without the move check each returns (exit 2). Two controls
//! make allowed moves from the same setups.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const linux = std.os.linux;
const cc = @import("coalition_connection");
const trip = @import("startup_trip_cases.zig");
const stops = @import("startup_trip_stops.zig");

/// Lets the simulator cases use `io.sim.Sim`; see src/io/sim.zig. This harness is a test
/// program, built only by `zig build test`, never installed.
pub const io_simulation = true;

const exit_early_panic: u8 = 1;
pub const exit_not_tripped: u8 = 2;
const exit_other_panic: u8 = 3;
pub const exit_setup_failed: u8 = 4;
const exit_child_reached: u8 = 5;
pub const exit_control_failed: u8 = 6;

comptime {
    const codes = [_]u8{
        trip.exit_finished,
        trip.exit_tripped,
        trip.exit_bad_argument,
        exit_early_panic,
        exit_not_tripped,
        exit_other_panic,
        exit_setup_failed,
        exit_child_reached,
        exit_control_failed,
    };
    for (codes, 0..) |a, i| {
        for (codes[i + 1 ..]) |b| assert(a != b);
    }
    // Every case's checks below run at compile time: under 50 branches each today (the
    // 101-case list needs more than the default 1,000), so 100 a case leaves room.
    @setEvalBranchQuota(100 * trip.cases_max);
    // Every case is checked here, not just the one a run picks: the running phase forbids
    // every call, so a running case that doesn't trip is a mistake in the list, and every
    // control's call needs an expectation in `bytesExpected`.
    for (trip.cases) |c| switch (c.target) {
        .startup_allocator => |on| {
            assert(c.trips or on.phase != .running);
            assert(c.trips or bytesExpected(on.call) != null);
        },
        .connection_table => |call| assert(c.trips != tableCallAllowed(call)),
        .real_io => |call| assert(c.trips != realCallAllowed(call)),
        .sim_io => |call| assert(c.trips != simCallAllowed(call)),
        .stop => |on| assert(c.trips != stops.callAllowed(on.call)),
        .table_count => |call| assert(c.trips != stops.countAllowed(call)),
        .http_response => |call| assert(c.trips != responseCallAllowed(call)),
        .http_response_in_place => |call| assert(c.trips != inPlaceCallAllowed(call)),
        .connection_state => |call| assert(c.trips != stateCallAllowed(call)),
    };
}

/// The case this run makes, by name, for the panic handler's messages. Set once the
/// argument has named a case; a global, because the panic handler takes no context.
var case_name: []const u8 = "(no case chosen yet)";
/// How the chosen case must stop if it trips; set with `case_name`.
var panic_expected: trip.Panic = .assertion;
/// Set just before the one call and cleared just after, so the panic handler can tell a
/// trip in that call from a panic anywhere else.
pub var armed: bool = false;
/// For a state-machine trip, how its panic message must begin: the machine's prefix, then
/// the pair's state and event, so a panic over some other pair doesn't pass. Set before the
/// call is armed; empty for every other case.
var unlisted_expected: [unlisted_expected_max]u8 = undefined;
var unlisted_expected_len: u32 = 0;
const unlisted_expected_max: u32 = 96;
/// Calls that reached the child allocator, counted by `Tripwire`.
pub var child_calls: u32 = 0;
pub var child_calls_armed: u32 = 0;

pub const panic = std.debug.FullPanic(onPanic);

/// No runtime assertions here: a failed one would panic inside the panic handler. The
/// exit codes it chooses between are checked distinct at compile time above.
fn onPanic(message: []const u8, first_trace_address: ?usize) noreturn {
    _ = first_trace_address;
    if (!armed) {
        std.debug.print("startup_trip: {s} panicked outside the call: {s}\n", .{ case_name, message });
        std.process.exit(exit_early_panic);
    }
    // std.debug.assert fails through `unreachable`, whose safety panic has this message;
    // the real type's execute panic and the state machine's begin with their own.
    const expected = switch (panic_expected) {
        .assertion => std.mem.eql(u8, message, trip.message_assertion),
        .execute_placeholder => std.mem.startsWith(u8, message, trip.message_execute_head),
        .unlisted_transition => unlisted_expected_len > 0 and
            std.mem.startsWith(u8, message, unlisted_expected[0..unlisted_expected_len]),
    };
    if (!expected) {
        std.debug.print("startup_trip: {s} panicked, but not as expected ({t}): {s}\n", .{
            case_name, panic_expected, message,
        });
        std.process.exit(exit_other_panic);
    }
    if (child_calls != child_calls_armed) {
        std.debug.print("startup_trip: {s} reached the child allocator before tripping\n", .{case_name});
        std.process.exit(exit_child_reached);
    }
    std.process.exit(trip.exit_tripped);
}

/// Forwards to a child allocator and counts every call that gets this far.
const Tripwire = struct {
    child: std.mem.Allocator,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn allocator(self: *Tripwire) std.mem.Allocator {
        assert(child_calls == 0);
        assert(!armed);
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Called first in every vtable function, before any assertion, so a panic that
    /// happens in here still counts as reaching the child.
    fn reached(context: *anyopaque) *Tripwire {
        child_calls += 1;
        assert(child_calls > 0);
        assert(child_calls <= 16); // The harness makes at most two child calls.
        return @ptrCast(@alignCast(context));
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self = reached(context);
        assert(len > 0);
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self = reached(context);
        assert(memory.len > 0);
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self = reached(context);
        assert(memory.len > 0);
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self = reached(context);
        assert(memory.len > 0);
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

const setup_len: u32 = 16;
/// The budget `main` gives the allocator; the table and the setup bytes each fit in it. The
/// real and simulator tables hold an entry for each cancel a full queue keeps in flight.
const budget_bytes: u64 = 2048;
/// The fixed child allocator's backing. Each allocation may be padded to its alignment, so
/// the backing leaves room for the whole budget plus padding on each of the two
/// allocations the table makes.
const backing_len: u32 = 2048 + 256;

comptime {
    assert(2 * setup_len <= budget_bytes);
    assert(trip.table_size * cc.live.connections.entry_bytes <= budget_bytes);
    assert(trip.real_table_size * cc.live.connections.entry_bytes <= budget_bytes);
    assert(trip.sim_table_size * cc.live.connections.entry_bytes <= budget_bytes);
    // A full queue holds every cancel its share allows.
    assert(trip.cancels_fill == cc.constants.io_cancels_in_flight_max);
    assert(budget_bytes + 2 * @alignOf(cc.live.connections.Entry) <= backing_len);
    assert(@TypeOf(trip.socket_base) == cc.live.connections.Socket);
}

pub fn main(init: std.process.Init.Minimal) void {
    // build.zig builds this file and src/root.zig in ReleaseSafe, so the guard's
    // assertions are compiled in. This checks the harness's own module; the library's
    // mode rests on the `trip_root` module in build.zig.
    comptime assert(builtin.optimize.runtimeSafety());
    const case = caseFromArguments(init.args) orelse {
        std.process.exit(trip.exit_bad_argument);
    };
    case_name = case.name;
    panic_expected = case.panic;
    assert(case.name.len > 0);

    // A fixed child keeps the run off the operating system's allocator.
    var backing: [backing_len]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&backing);
    var tripwire: Tripwire = .{ .child = fixed.allocator() };
    var startup = cc.StartupAllocator.init(tripwire.allocator(), budget_bytes);
    switch (case.target) {
        .startup_allocator => |on| runAllocatorCase(&startup, &fixed, on.phase, on.call, case),
        .connection_table => |call| runTableCase(&startup, call, case),
        .real_io => |call| runRealCase(&startup, call, case),
        .sim_io => |call| runSimCase(&startup, call, case),
        .stop => |on| switch (on.on) {
            .real => stops.runReal(&startup, on.call, case),
            .sim => stops.runSim(&startup, on.call, case),
            .epoll => stops.runEpoll(&startup, on.call, case),
        },
        .table_count => |call| stops.runCount(&startup, call, case),
        .http_response => |call| runResponseCase(&startup, call, case),
        .http_response_in_place => |call| runInPlaceCase(&startup, call, case),
        .connection_state => |call| runStateCase(&startup, call, case),
    }
}

fn runAllocatorCase(
    startup: *cc.StartupAllocator,
    fixed: *const std.heap.FixedBufferAllocator,
    phase: trip.Phase,
    call: trip.AllocatorCall,
    case: trip.Case,
) noreturn {
    assert(startup.bytes_live == 0);
    assert(startup.phase == .startup);
    const gpa = startup.allocator();
    const memory = gpa.alloc(u8, setup_len) catch |err| switch (err) {
        error.OutOfMemory => {
            std.debug.print("startup_trip: {s} setup could not allocate\n", .{case.name});
            std.process.exit(exit_setup_failed);
        },
    };
    assert(memory.len == setup_len);
    assert(startup.bytes_live == setup_len);
    assert(child_calls == 1);

    enterPhase(startup, phase);

    child_calls_armed = child_calls;
    armed = true;
    const result = callOnce(startup, gpa, memory, call);
    armed = false;

    if (case.trips) {
        std.debug.print("startup_trip: {s} returned without tripping: the guard is missing\n", .{case.name});
        std.process.exit(exit_not_tripped);
    }
    if (!controlHeld(startup, fixed, result, call)) {
        std.debug.print("startup_trip: {s} control failed: granted={s} bytes_live={d} child calls={d}\n", .{
            case.name, if (result.ok) "yes" else "no", startup.bytes_live, child_calls - child_calls_armed,
        });
        std.process.exit(exit_control_failed);
    }
    std.process.exit(trip.exit_finished);
}

/// The case named by the one argument after the program's name, or null, after saying
/// why on stderr, when there isn't exactly one argument or it names no case.
fn caseFromArguments(arguments: std.process.Args) ?trip.Case {
    assert(!armed);
    assert(child_calls == 0);
    var iterator: std.process.Args.Iterator = .init(arguments);
    _ = iterator.skip(); // The program's own name.
    const name = iterator.next() orelse {
        std.debug.print("{s}", .{trip.say_none});
        return null;
    };
    if (iterator.next() != null) {
        std.debug.print("{s}", .{trip.say_more});
        return null;
    }
    const index = trip.find(name) orelse {
        std.debug.print("{s}{s}{s}", .{ trip.say_unknown_head, name, trip.say_unknown_tail });
        return null;
    };
    assert(index < trip.cases.len);
    assert(std.mem.eql(u8, trip.cases[index].name, name));
    return trip.cases[index];
}

fn enterPhase(startup: *cc.StartupAllocator, phase: trip.Phase) void {
    assert(startup.phase == .startup);
    assert(!armed);
    if (phase != .startup) startup.finishStartup();
    if (phase == .shutdown) startup.beginShutdown();
    assert(std.mem.eql(u8, @tagName(startup.phase), @tagName(phase)));
    assert(startup.allocationAllowed() == (phase == .startup));
}

const CallResult = struct {
    /// Whether the allocator granted the call.
    ok: bool,
};

/// Makes the case's one call; nothing else runs while `armed` is set. Every size differs
/// from the live 16 bytes, so std.mem.Allocator passes each call to the vtable.
fn callOnce(startup: *cc.StartupAllocator, gpa: std.mem.Allocator, memory: []u8, call: trip.AllocatorCall) CallResult {
    assert(armed);
    assert(child_calls == child_calls_armed);
    assert(memory.len == setup_len);
    return switch (call) {
        .alloc => if (gpa.alloc(u8, 8)) |_| .{ .ok = true } else |err| switch (err) {
            error.OutOfMemory => .{ .ok = false },
        },
        .resize_grow => .{ .ok = gpa.resize(memory, 32) },
        .resize_shrink => .{ .ok = gpa.resize(memory, 8) },
        .resize_zero => .{ .ok = gpa.resize(memory, 0) },
        .remap_grow => .{ .ok = gpa.remap(memory, 32) != null },
        .remap_shrink => .{ .ok = gpa.remap(memory, 8) != null },
        .free => free: {
            gpa.free(memory);
            break :free .{ .ok = true };
        },
        .free_oversize => free: {
            gpa.free(memory.ptr[0..32]);
            break :free .{ .ok = true };
        },
        .get_allocator => get: {
            _ = startup.allocator();
            break :get .{ .ok = true };
        },
        .finish_startup => finish: {
            startup.finishStartup();
            break :finish .{ .ok = true };
        },
        .begin_shutdown => begin: {
            startup.beginShutdown();
            break :begin .{ .ok = true };
        },
    };
}

/// The live bytes a control's call leaves, or null for a call no control makes. The
/// comptime block above checks every control case has one.
fn bytesExpected(call: trip.AllocatorCall) ?u64 {
    comptime assert(setup_len == 16);
    const bytes: ?u64 = switch (call) {
        .alloc => setup_len + 8,
        .resize_grow, .remap_grow => 32,
        .resize_shrink, .remap_shrink => 8,
        .free, .resize_zero => 0,
        .free_oversize, .get_allocator, .finish_startup, .begin_shutdown => null,
    };
    // Every expectation fits the budget main gives the allocator.
    assert(bytes == null or bytes.? <= 2 * setup_len);
    return bytes;
}

/// A control's call must be granted, reach the child exactly once, and leave bytes_live
/// at what the call implies.
fn controlHeld(
    startup: *const cc.StartupAllocator,
    fixed: *const std.heap.FixedBufferAllocator,
    result: CallResult,
    call: trip.AllocatorCall,
) bool {
    assert(!armed);
    // The comptime block at the top proves every control's call has an expectation.
    const bytes_or_null = bytesExpected(call);
    assert(bytes_or_null != null);
    const bytes_expected = bytes_or_null.?;
    if (!result.ok) return false;
    if (child_calls - child_calls_armed != 1) return false;
    if (startup.bytes_live != bytes_expected) return false;
    // A free of the child's last allocation hands its bytes back.
    if (bytes_expected == 0 and fixed.end_index != 0) return false;
    return true;
}

pub const connections = cc.live.connections;
pub const Entry = connections.Entry;

/// Whether the table allows `call`: the controls, on an entry in use. The cases file says
/// the same through each case's outcome, and the comptime block at the top checks the two
/// agree.
fn tableCallAllowed(call: trip.TableCall) bool {
    const allowed = switch (call) {
        .get_idle,
        .set_state_to_writing,
        .get_writing,
        .set_state_to_idle,
        .release_closing,
        .set_state_head_to_body,
        .set_state_closing_to_closing,
        => true,
        .set_state_writing_to_head,
        .set_state_head_to_idle,
        .set_state_closing_to_writing,
        .release_idle,
        .release_writing,
        .release_idle_busy,
        .release_free,
        .get_free,
        .set_state_free,
        .release_free_stale_socket,
        .get_free_stale_socket,
        .set_state_to_free,
        .release_out_of_range,
        .get_out_of_range,
        .set_state_out_of_range,
        .lookup_out_of_range,
        .lookup_index_max,
        .release_stale,
        .get_stale,
        .set_state_stale,
        .get_stale_top_bit,
        .send_completed_stale,
        .send_completed_free,
        .send_completed_uncounted,
        => false,
    };
    // Every allowed call names an entry in use under its live generation; every forbidden
    // one names the free entry, an id out of range, a stale generation, an uncounted send,
    // or a move the state machine doesn't make (a move to free among them), worked out from
    // the state the entry is in when the call is made.
    const parts: connections.IdParts = @bitCast(tableCallId(call));
    const live = parts.index < trip.table_size and parts.index != trip.free_id and
        parts.generation == live_generation;
    const move_ok = if (!live) true else if (tableMoveTo(call)) |to|
        cc.live.connection_state.moves(tableStateAtCall(call), to)
    else
        true;
    // Release frees an entry only from closing, where the state machine frees one.
    const release_ok = if (!live or !tableCallReleases(call)) true else tableStateAtCall(call) == .closing;
    assert(allowed == (live and call != .send_completed_uncounted and move_ok and release_ok));
    return allowed;
}

/// Whether the case's call is a release.
fn tableCallReleases(call: trip.TableCall) bool {
    const releases = switch (call) {
        .release_free,
        .release_free_stale_socket,
        .release_out_of_range,
        .release_stale,
        .release_idle,
        .release_writing,
        .release_idle_busy,
        .release_closing,
        => true,
        else => false,
    };
    // A release is never a setState, and the harness moves first only before a release
    // from closing among them.
    assert(!releases or tableMoveTo(call) == null);
    assert(!releases or tableMoveFirst(call) == null or call == .release_closing);
    return releases;
}

/// The state the entry a live call names is in when the call is made: its setup state, or
/// the one the harness moves it to first.
fn tableStateAtCall(call: trip.TableCall) connections.State {
    const index = tableCallIndex(call);
    assert(index < trip.table_size and index != trip.free_id);
    const setup: connections.State = if (index == trip.writing_id) .writing else .idle;
    const state = tableMoveFirst(call) orelse setup;
    // The harness moves only the idle entry first, and the writing entry only to closing
    // before its release, so otherwise the writing entry is always writing.
    assert(index != trip.writing_id or state == .writing or call == .release_closing);
    return state;
}

/// The state the harness moves the idle entry to before the call, through a move the state
/// machine makes, or null where the call needs the setup as it is.
fn tableMoveFirst(call: trip.TableCall) ?connections.State {
    const first: ?connections.State = switch (call) {
        .set_state_head_to_idle, .set_state_head_to_body => .reading_head,
        .set_state_closing_to_writing, .set_state_closing_to_closing => .closing,
        .release_closing => .closing,
        else => null,
    };
    // Only the idle entry is moved first, or the writing one to closing before its release,
    // and never to free or back to idle.
    assert(first == null or tableCallIndex(call) == trip.idle_id or call == .release_closing);
    assert(first == null or (first.? != .free and first.? != .idle));
    return first;
}

/// The state a setState call asks for, or null for a call that isn't a setState.
fn tableMoveTo(call: trip.TableCall) ?connections.State {
    const to: ?connections.State = switch (call) {
        .set_state_free, .set_state_out_of_range, .set_state_stale, .set_state_to_writing => .writing,
        .set_state_closing_to_writing => .writing,
        .set_state_to_free => .free,
        .set_state_to_idle, .set_state_head_to_idle => .idle,
        .set_state_writing_to_head => .reading_head,
        .set_state_head_to_body => .reading_body,
        .set_state_closing_to_closing => .closing,
        else => null,
    };
    // Every call moved first is a setState but the release from closing, and only one call
    // asks for free, the move only release may make.
    assert(to != null or tableMoveFirst(call) == null or call == .release_closing);
    assert((to == .free) == (call == .set_state_to_free));
    return to;
}

/// The generation of every entry the harness holds in use: none of them is ever released.
const live_generation: connections.Generation = 0;

/// The entry index the call names.
fn tableCallIndex(call: trip.TableCall) u32 {
    const index: u32 = switch (call) {
        .release_free, .get_free, .set_state_free, .send_completed_free => trip.free_id,
        .send_completed_stale, .send_completed_uncounted => trip.idle_id,
        .release_free_stale_socket, .get_free_stale_socket => trip.free_id,
        .release_out_of_range, .get_out_of_range, .set_state_out_of_range => trip.table_size,
        .lookup_out_of_range => trip.table_size,
        .lookup_index_max => std.math.maxInt(connections.Index),
        .release_idle, .get_idle, .set_state_to_writing, .set_state_to_free => trip.idle_id,
        .release_idle_busy => trip.idle_id,
        .release_stale, .get_stale, .set_state_stale, .get_stale_top_bit => trip.idle_id,
        .release_writing, .get_writing, .set_state_to_idle => trip.writing_id,
        .release_closing => trip.writing_id,
        .set_state_writing_to_head => trip.writing_id,
        .set_state_head_to_idle, .set_state_head_to_body => trip.idle_id,
        .set_state_closing_to_writing, .set_state_closing_to_closing => trip.idle_id,
    };
    assert(index <= trip.table_size or
        (call == .lookup_index_max and index == std.math.maxInt(connections.Index)));
    assert(index != trip.free_id or call != .set_state_to_free);
    return index;
}

/// The generation of the free entry, released once during setup: the id the next acquire
/// would hand out carries it, so a call naming the free entry through that id passes the
/// generation check and only the state check can stop it.
const free_generation: connections.Generation = live_generation +% 1;

/// The generation's top bit: an id that differs from a live one only there must be stale.
const generation_top_bit: connections.Generation =
    @as(connections.Generation, 1) << (@bitSizeOf(connections.Generation) - 1);

/// The id the call names: its entry's index under that entry's current generation, except
/// for the stale cases, which carry the generation before it (wrapping), or the live one
/// with only its top bit flipped; no live id holds either, so only the generation check
/// can stop them, and it must compare every bit.
fn tableCallId(call: trip.TableCall) connections.PeerId {
    const stale = call == .release_stale or call == .get_stale or call == .set_state_stale or
        call == .get_stale_top_bit or call == .send_completed_stale;
    const index = tableCallIndex(call);
    const generation: connections.Generation = if (call == .get_stale_top_bit)
        live_generation ^ generation_top_bit
    else if (stale)
        live_generation -% 1
    else if (index == trip.free_id)
        free_generation
    else
        live_generation;
    assert(!stale or index == trip.idle_id); // A stale id names an entry in use.
    assert(index < trip.table_size or generation == live_generation);
    return @bitCast(connections.IdParts{ .index = @intCast(index), .generation = generation });
}

fn socketOf(id: u32) connections.Socket {
    assert(id < trip.table_size);
    const socket = trip.socket_base + @as(connections.Socket, @intCast(id));
    assert(socket >= 0);
    return socket;
}

/// Builds a table of `table_size` entries during startup, acquires every entry, moves
/// `writing_id` to writing, releases `free_id`, ends startup, and makes the case's one call.
fn runTableCase(startup: *cc.StartupAllocator, call: trip.TableCall, case: trip.Case) noreturn {
    assert(startup.bytes_live == 0);
    assert(startup.phase == .startup);
    var table = connections.Table.init(startup.allocator(), trip.table_size) catch |err| switch (err) {
        error.OutOfMemory => {
            std.debug.print("startup_trip: {s} setup could not allocate the table\n", .{case.name});
            std.process.exit(exit_setup_failed);
        },
    };
    var id: u32 = 0;
    while (id < trip.table_size) : (id += 1) {
        const acquired = table.acquire(socketOf(id)) catch |err| switch (err) {
            error.TableFull => {
                std.debug.print("startup_trip: {s} setup found the table full\n", .{case.name});
                std.process.exit(exit_setup_failed);
            },
        };
        assert(acquired == id);
    }
    assert(id == trip.table_size);
    table.setState(trip.writing_id, .writing);
    // Closing first, as the state machine frees an entry. The harness never counts a send,
    // so nothing holds a release back.
    table.setState(trip.free_id, .closing);
    const freed = table.release(trip.free_id) catch |err| switch (err) {
        error.OperationsInFlight => setupFailed(case, "found a send counted on the entry to free"),
    };
    assert(freed == socketOf(trip.free_id));
    startup.finishStartup();
    table.assertInvariants();
    assert(table.count() == trip.table_size - 1);
    assert(table.entries[trip.free_id].state == .free);
    assert(table.entries[trip.idle_id].state == .idle);
    assert(table.entries[trip.writing_id].state == .writing);
    if (tableMoveFirst(call)) |first| table.setState(tableCallId(call), first);
    if (call == .release_free_stale_socket or call == .get_free_stale_socket) {
        // A valid-looking socket in a free entry, as a stale field would leave.
        table.entries[trip.free_id].socket = socketOf(trip.free_id);
    }
    if (call == .release_idle_busy) {
        // A send counted on the idle entry, so release has both of its reasons to stop it.
        table.entries[trip.idle_id].sends_in_flight = 1;
    }
    if (call == .send_completed_stale or call == .send_completed_free) {
        // A send counted on the entry the id names, so the count check passes and only the
        // id checks can stop the call.
        table.entries[tableCallIndex(call)].sends_in_flight = 1;
    }
    var before: [trip.table_size]Entry = undefined;
    @memcpy(&before, table.entries);

    child_calls_armed = child_calls;
    armed = true;
    const socket = callTable(&table, call);
    armed = false;

    if (case.trips) {
        std.debug.print("startup_trip: {s} returned without tripping: the check is missing\n", .{case.name});
        std.process.exit(exit_not_tripped);
    }
    if (!tableControlHeld(&table, &before, call, socket)) {
        std.debug.print("startup_trip: {s} control failed: count={d} child calls={d}\n", .{
            case.name, table.count(), child_calls - child_calls_armed,
        });
        std.process.exit(exit_control_failed);
    }
    std.process.exit(trip.exit_finished);
}

/// Makes the case's one table call on the id it names; nothing else runs while `armed` is
/// set. Returns the socket the call handed back, or -1 for a call that returns none.
fn callTable(table: *connections.Table, call: trip.TableCall) connections.Socket {
    assert(armed);
    assert(child_calls == child_calls_armed);
    const id: connections.PeerId = tableCallId(call);
    return switch (call) {
        .release_free,
        .release_free_stale_socket,
        .release_out_of_range,
        .release_idle,
        .release_writing,
        .release_idle_busy,
        .release_closing,
        .release_stale,
        // The harness never counts a send, so a refusal can only mean the table is wrong:
        // -2 matches no socket, and the control fails.
        => table.release(id) catch |err| switch (err) {
            error.OperationsInFlight => -2,
        },
        .get_free,
        .get_free_stale_socket,
        .get_out_of_range,
        .get_stale,
        .get_stale_top_bit,
        .get_idle,
        .get_writing,
        => table.get(id).socket,
        .set_state_free,
        .set_state_out_of_range,
        .set_state_stale,
        .set_state_to_writing,
        .set_state_to_free,
        .set_state_to_idle,
        .set_state_writing_to_head,
        .set_state_head_to_idle,
        .set_state_closing_to_writing,
        .set_state_head_to_body,
        .set_state_closing_to_closing,
        => state: {
            table.setState(id, tableMoveTo(call).?);
            break :state -1;
        },
        .send_completed_stale, .send_completed_free, .send_completed_uncounted => completed: {
            table.sendCompleted(id);
            break :completed -1;
        },
        .lookup_out_of_range, .lookup_index_max => lookup: {
            _ = table.lookup(id);
            break :lookup -1;
        },
    };
}

/// A control's call must touch no allocator, hand back the right socket, change only the
/// entry it names, and leave that entry as the call implies, with the free stack and the
/// entries agreeing.
fn tableControlHeld(
    table: *const connections.Table,
    before: *const [trip.table_size]Entry,
    call: trip.TableCall,
    socket: connections.Socket,
) bool {
    assert(!armed);
    const index = tableCallIndex(call);
    assert(index < trip.table_size and index != trip.free_id);
    if (child_calls != child_calls_armed) return false;
    var other: u32 = 0;
    while (other < trip.table_size) : (other += 1) {
        if (other == index) continue;
        if (!std.meta.eql(table.entries[other], before[other])) return false;
    }
    assert(other == trip.table_size);
    const entry = table.entries[index];
    const expected: Entry = switch (call) {
        // A release advances the entry's generation, so the id it was called with is stale.
        .release_closing => .{
            .socket = -1,
            .state = .free,
            .generation = before[index].generation +% 1,
        },
        .get_idle, .get_writing => before[index],
        .set_state_to_writing,
        .set_state_to_idle,
        .set_state_head_to_body,
        .set_state_closing_to_closing,
        => state: {
            var moved = before[index];
            moved.state = tableMoveTo(call).?;
            break :state moved;
        },
        else => unreachable, // tableCallAllowed: the comptime block admits only these.
    };
    if (!std.meta.eql(entry, expected)) return false;
    const released = call == .release_closing;
    const socket_expected: connections.Socket = if (call == .get_idle or call == .get_writing or released)
        socketOf(index)
    else
        -1;
    if (socket != socket_expected) return false;
    const count_expected: u32 = if (released) trip.table_size - 2 else trip.table_size - 1;
    if (table.count() != count_expected) return false;
    if (released and table.free_indices[table.free_count - 1] != index) return false;
    if (released and table.lookup(tableCallId(call)) != null) return false;
    return tableAgrees(table);
}

/// Whether the free stack and the entries agree: every stacked index names a free entry and
/// is stacked once, every free entry is stacked, and no free entry holds a socket. The
/// table's own `assertInvariants` checks the same, but a failed assertion here would read
/// as a panic outside the call.
fn tableAgrees(table: *const connections.Table) bool {
    assert(!armed);
    assert(table.entries.len == trip.table_size);
    if (table.capacity() != trip.table_size) return false;
    if (table.free_count > trip.table_size) return false;
    var stacked: [trip.table_size]bool = @splat(false);
    for (table.free_indices[0..table.free_count]) |index| {
        if (index >= trip.table_size) return false;
        if (stacked[index] or table.entries[index].state != .free) return false;
        stacked[index] = true;
    }
    for (table.entries, stacked) |entry, is_stacked| {
        if ((entry.state == .free) != is_stacked) return false;
        if (entry.state == .free and entry.socket != -1) return false;
    }
    return true;
}

pub const Real = cc.io.real.Real;
/// The epoll type runs the real type's receive-and-cancel cases (sim/startup_trip_stops.zig).
pub const Epoll = cc.io.epoll.Epoll;
/// The real type's ring depth: operations it holds in flight before QueueFull.
pub const slots_max: u32 = cc.constants.io_operations_in_flight_max;
/// Sends the real type holds in flight before it refuses the next with SlotsKeptForAccepts; the
/// rest of the ring is kept for accepts.
pub const send_slots_max: u32 = cc.constants.io_shared_in_flight_max;
/// Empty polls `drain` and `drainReading` allow, 1 ms apart, over the whole drain. Reason:
/// a socketpair send completes during the submitting system call, or, when the far end's
/// buffer is full, as soon as `drainReading` reads it; a second is ample even on a loaded
/// CI machine.
pub const poll_attempts_max: u32 = 1_000;
/// The id of the first fill send, on the real type and the simulator alike; the fills
/// number their operations up from it. The duplicate-id cases resubmit it while that send
/// is still in flight.
pub const first_fill_id: cc.io.OperationId = 1;
/// The operation id the send control uses: one past the last id any fill hands out, so no
/// fill operation shares it.
pub const send_peer_id: cc.io.OperationId = first_fill_id + slots_max;
/// The byte each fill send carries.
pub const fill_byte: u8 = 'x';
/// The listening socket the simulator's fill accepts on in each slot kept for accepts: below
/// the fake sockets the simulator gives arrivals, as a real listener's number would be.
pub const fill_listener: cc.io.Socket = 3;

/// Whether the real type allows `call`: the controls. The cases file says the same through
/// each case's outcome, and the comptime block at the top checks the two agree.
fn realCallAllowed(call: trip.RealCall) bool {
    const allowed = switch (call) {
        .now_fresh, .send_peer, .send_slots_full => true,
        .now_after_max,
        .submit_execute,
        .send_free,
        .send_free_stale_socket,
        .send_out_of_range,
        .send_free_slots_full,
        .send_free_queue_full,
        .send_duplicate_id_slots_full,
        .send_duplicate_id_queue_full,
        .init_running,
        .accept_second,
        .accept_second_queue_full,
        => false,
    };
    // The controls are the clock read and the two sends to the entry in use under a fresh
    // id; every case that fills the ring is a send or a second accept.
    const fresh_send = realCallPeer(call) == trip.real_peer_id and !realCallDuplicatesId(call);
    assert(allowed == (call == .now_fresh or fresh_send));
    assert(!realCallFillsRing(call) or realCallPeer(call) != null or realCallFillsAccept(call));
    return allowed;
}

/// The peer a send case names, or null for a call that sends nothing. The free entry was
/// released once during setup, so it is named under its advanced generation: the id the
/// next acquire would hand out, which only the table's state check can refuse.
fn realCallPeer(call: trip.RealCall) ?cc.io.PeerId {
    const free_peer: cc.io.PeerId = @bitCast(connections.IdParts{
        .index = trip.real_free_id,
        .generation = free_generation,
    });
    const peer: ?cc.io.PeerId = switch (call) {
        .send_free, .send_free_stale_socket, .send_free_slots_full, .send_free_queue_full => free_peer,
        .send_out_of_range => trip.real_table_size,
        .send_peer,
        .send_slots_full,
        .send_duplicate_id_slots_full,
        .send_duplicate_id_queue_full,
        => trip.real_peer_id,
        .now_after_max,
        .submit_execute,
        .init_running,
        .now_fresh,
        .accept_second,
        .accept_second_queue_full,
        => null,
    };
    // Only the two send controls and the duplicate-id sends name the entry in use; the
    // other forbidden sends name the free entry or an id past the table.
    const index: ?connections.Index = if (peer) |id| @as(connections.IdParts, @bitCast(id)).index else null;
    assert(index == null or index.? <= trip.real_table_size);
    const names_peer = call == .send_peer or call == .send_slots_full or realCallDuplicatesId(call);
    assert((peer == trip.real_peer_id) == names_peer);
    return peer;
}

/// Whether the case's send reuses the id of the first fill send, still in flight, rather
/// than `send_peer_id`. Such a send names the entry in use, so only the distinct-id check
/// can stop it. Calls no other case helper, so the helpers' cross-checks can call it.
fn realCallDuplicatesId(call: trip.RealCall) bool {
    const duplicates = switch (call) {
        .send_duplicate_id_slots_full, .send_duplicate_id_queue_full => true,
        .now_after_max,
        .submit_execute,
        .send_free,
        .send_free_stale_socket,
        .send_out_of_range,
        .send_free_slots_full,
        .send_free_queue_full,
        .init_running,
        .now_fresh,
        .send_peer,
        .send_slots_full,
        .accept_second,
        .accept_second_queue_full,
        => false,
    };
    // Never a control: the controls send under `send_peer_id`, which no fill uses.
    assert(!duplicates or (call != .send_peer and call != .send_slots_full));
    assert(send_peer_id != first_fill_id);
    return duplicates;
}

/// Whether the case fills every slot of the ring a send may take before its call.
fn realCallFillsRing(call: trip.RealCall) bool {
    const fills = switch (call) {
        .send_free_slots_full,
        .send_slots_full,
        .send_free_queue_full,
        .send_duplicate_id_slots_full,
        .send_duplicate_id_queue_full,
        .accept_second_queue_full,
        => true,
        .now_after_max,
        .submit_execute,
        .send_free,
        .send_free_stale_socket,
        .send_out_of_range,
        .init_running,
        .now_fresh,
        .send_peer,
        .accept_second,
        => false,
    };
    // Sends that meet a full share, or a full ring; only `send_slots_full` is a control.
    const control_send = realCallPeer(call) == trip.real_peer_id and !realCallDuplicatesId(call);
    assert(!fills or (call == .send_slots_full) == control_send);
    // A duplicate id needs the fill, since its id is the first fill send's; this list and
    // the one in `realCallDuplicatesId` are kept separately and must agree.
    assert(fills or !realCallDuplicatesId(call));
    // Every case that fills is a send but the second accept on a full ring.
    assert(!fills or realCallPeer(call) != null or call == .accept_second_queue_full);
    return fills;
}

/// Whether the case also puts an accept in the slot kept for accepts, so the whole ring is
/// in use and the next submission of any kind meets QueueFull.
fn realCallFillsAccept(call: trip.RealCall) bool {
    const fills = call == .send_free_queue_full or call == .send_duplicate_id_queue_full or
        call == .accept_second or call == .accept_second_queue_full;
    // The accept goes in after every send the ring may take, but for the second accept on
    // an otherwise empty ring.
    assert(!fills or realCallFillsRing(call) or call == .accept_second);
    // Never a control: the controls are the clock read and the sends to the entry in use
    // under a fresh id, worked out here as in `realCallAllowed`, which calls this.
    const fresh_send = realCallPeer(call) == trip.real_peer_id and !realCallDuplicatesId(call);
    assert(!fills or (call != .now_fresh and !fresh_send));
    return fills;
}

/// Whether the case's call is a second accept, on the listener `fillAccept` opened.
fn realCallSecondAccept(call: trip.RealCall) bool {
    const second = call == .accept_second or call == .accept_second_queue_full;
    // The first accept waits on the ring when the second is tried.
    assert(!second or realCallFillsAccept(call));
    assert(!second or realCallPeer(call) == null);
    return second;
}

/// What a real-I/O call handed back, for the controls' checks.
const RealResult = struct {
    /// A clock call's reading; 0 for any other call.
    reading: cc.io.Instant = 0,
    /// The kernel's monotonic clock read just before and just after the call, so a reading
    /// can be checked against a clock the real type doesn't keep.
    clock_before: cc.io.Instant = 0,
    clock_after: cc.io.Instant = 0,
    /// Whether a submit returned QueueFull.
    queue_full: bool = false,
    /// Whether a send or a statement returned SlotsKeptForAccepts.
    slots_kept_for_accepts: bool = false,
    /// Whether a submit returned AcceptTooSoon, which no call here should meet: the harness
    /// never completes an accept with Backpressure.
    accept_too_soon: bool = false,
    /// Whether a submit returned CancelsFull, which no call here should meet: none is a
    /// cancel.
    cancels_full: bool = false,
};

/// The state a real-I/O control's call must leave as it was, or change as it says.
const RealBefore = struct {
    entries: [trip.real_table_size]Entry,
    in_flight: u32,
    submitted: u64,
    completed: u64,
    last: cc.io.Instant,
    /// The submission queue's tail: a refused submission must not take an entry.
    sqe_tail: u32,
    free_count: u32,
};

pub fn setupFailed(case: trip.Case, comptime what: []const u8) noreturn {
    assert(!armed); // A failure inside the call is the case's result, not a setup failure.
    assert(what.len > 0);
    std.debug.print("startup_trip: {s} setup failed: " ++ what ++ "\n", .{case.name});
    std.process.exit(exit_setup_failed);
}

/// Builds a `real_table_size`-entry table during startup with `real_peer_id` holding one
/// end of a socketpair and `real_free_id` released again, sets up the real type on it
/// (unless the case does that itself, too late), ends startup, and makes the case's call.
fn runRealCase(startup: *cc.StartupAllocator, call: trip.RealCall, case: trip.Case) noreturn {
    assert(startup.bytes_live == 0);
    assert(startup.phase == .startup);
    const pair = socketPair(case);
    const local = pair[0];
    const remote = pair[1];
    var table = realTable(startup, case, local);

    var real: Real = undefined;
    if (call != .init_running) {
        real = Real.init(startup, &table, linux.geteuid()) catch |err| {
            std.debug.print("startup_trip: {s} setup failed: no io_uring ring ({t})\n", .{ case.name, err });
            std.process.exit(exit_setup_failed);
        };
        assert(real.inFlight() == 0);
    }
    startup.finishStartup();
    table.assertInvariants();
    assert(table.count() == trip.real_table_size - 1);
    assert(table.entries[trip.real_free_id].state == .free);
    assert(table.entries[trip.real_free_id].socket == -1);
    assert(table.get(trip.real_peer_id).socket == local);

    switch (call) {
        .now_after_max => real.last = std.math.maxInt(cc.io.Instant),
        // The descriptor the entry held before it was released, as a stale field keeps it,
        // so only the state check can stop the send.
        .send_free_stale_socket,
        .send_free_slots_full,
        .send_free_queue_full,
        => table.entries[trip.real_free_id].socket = local,
        else => {},
    }
    const accept_listener = fillRealCase(&real, call, case);

    var before: RealBefore = undefined;
    @memcpy(&before.entries, table.entries);
    if (call != .init_running) {
        before.in_flight = real.inFlight();
        before.submitted = real.submitted;
        before.completed = real.completed;
        before.last = real.last;
        before.sqe_tail = real.ring.sq.sqe_tail;
        before.free_count = real.free_count;
    }

    child_calls_armed = child_calls;
    armed = true;
    const result = callReal(&real, startup, &table, call, accept_listener);
    armed = false;

    if (case.trips) {
        std.debug.print("startup_trip: {s} returned without tripping: the check is missing\n", .{case.name});
        std.process.exit(exit_not_tripped);
    }
    if (!realControlHeld(&real, &table, &before, call, result, local, remote)) {
        std.debug.print("startup_trip: {s} control failed: in flight={d} submitted={d} child calls={d}\n", .{
            case.name, real.inFlight(), real.submitted, child_calls - child_calls_armed,
        });
        std.process.exit(exit_control_failed);
    }
    std.process.exit(trip.exit_finished);
}

/// Fills what the case's call must meet before it is armed: the sends' share of the ring,
/// the cancels' slots and the accept's, as the call asks. Returns the listener the accept
/// waits on, or -1 with no accept.
fn fillRealCase(real: *Real, call: trip.RealCall, case: trip.Case) linux.fd_t {
    assert(!armed);
    if (realCallFillsRing(call)) fillRing(real, case);
    // A full ring holds the cancels' share too: the ring's slots past the sends' are the
    // cancels' and the accept's.
    if (realCallFillsRing(call) and realCallFillsAccept(call)) fillCancels(real, case);
    // The accept waits on a listener nobody connects to; the case trips before it matters.
    var accept_listener: linux.fd_t = -1;
    if (realCallFillsAccept(call)) accept_listener = fillAccept(real, case);
    // Checked before the call is armed, so a broken setup is a setup panic (exit 1), never
    // a trip: a second accept meets the first, still in flight, on the listener it uses.
    assert(realCallFillsAccept(call) == (accept_listener >= 0));
    assert(!realCallSecondAccept(call) or real.share.accepts_in_flight == 1);
    if (realCallDuplicatesId(call)) assertFirstFillInFlight(real);
    return accept_listener;
}

/// Both ends of a fresh stream socketpair: the first goes in the table, the second is the
/// far end the send control reads.
pub fn socketPair(case: trip.Case) [2]linux.fd_t {
    assert(!armed);
    var fds: [2]linux.fd_t = .{ -1, -1 };
    const flags = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, flags, 0, &fds)) != .SUCCESS) {
        setupFailed(case, "no socketpair");
    }
    assert(fds[0] >= 0 and fds[1] >= 0);
    assert(fds[0] != fds[1]);
    return fds;
}

/// A `real_table_size`-entry table, built during startup, with `real_peer_id` holding
/// `local` and `real_free_id` released again.
pub fn realTable(
    startup: *cc.StartupAllocator,
    case: trip.Case,
    local: linux.fd_t,
) connections.Table {
    assert(startup.phase == .startup);
    assert(local >= 0);
    var table = connections.Table.init(startup.allocator(), trip.real_table_size) catch |err| switch (err) {
        error.OutOfMemory => setupFailed(case, "could not allocate the table"),
    };
    var id: u32 = 0;
    while (id < trip.real_table_size) : (id += 1) {
        // Every entry holds the local end; all but one are released again below.
        const acquired = table.acquire(local) catch |err| switch (err) {
            error.TableFull => setupFailed(case, "found the table full"),
        };
        assert(acquired == id);
    }
    assert(id == trip.real_table_size);
    // Closing first, as the state machine frees an entry. Nothing has been sent yet, so
    // nothing holds the release back.
    table.setState(trip.real_free_id, .closing);
    const freed = table.release(trip.real_free_id) catch |err| switch (err) {
        error.OperationsInFlight => setupFailed(case, "found a send counted on the entry to free"),
    };
    assert(freed == local);
    assert(table.count() == trip.real_table_size - 1);
    return table;
}

/// Puts a one-byte send to the entry in use in every slot of the ring a send may take,
/// before the call. Only the slots kept for accepts stay free.
fn fillRing(real: *Real, case: trip.Case) void {
    assert(!armed);
    assert(real.inFlight() == 0);
    var filled: u32 = 0;
    while (filled < send_slots_max) : (filled += 1) {
        const send: cc.io.Send = .{ .peer = trip.real_peer_id, .bytes = &.{fill_byte} };
        real.submit(.{ .id = first_fill_id + filled, .operation = .{ .send = send } }) catch |err| switch (err) {
            error.QueueFull, error.SlotsKeptForAccepts => setupFailed(case, "the ring filled early"),
            error.CancelsFull => setupFailed(case, "a refusal only a cancel meets"),
            error.AcceptTooSoon => setupFailed(case, "a send was refused as an early accept"),
        };
    }
    assert(real.inFlight() == send_slots_max);
    assert(real.free_count == slots_max - send_slots_max);
}

/// Puts a cancel of each of the `cancels_fill` entries from `real_cancel_first` in every
/// slot kept for cancels, after `fillRing`. Each entry holds the same socket as the entry
/// in use, so the kernel may cancel the fill's sends: no case polls before it trips.
fn fillCancels(real: *Real, case: trip.Case) void {
    assert(!armed);
    assert(real.inFlight() == send_slots_max);
    var filled: u32 = 0;
    while (filled < trip.cancels_fill) : (filled += 1) {
        const cancel: cc.io.Cancel = .{ .peer = trip.real_cancel_first + filled };
        const id = first_fill_id + send_slots_max + filled;
        real.submit(.{ .id = id, .operation = .{ .cancel = cancel } }) catch |err| switch (err) {
            error.QueueFull, error.CancelsFull => setupFailed(case, "the cancels' slots filled early"),
            error.SlotsKeptForAccepts => setupFailed(case, "a cancel was refused as a send"),
            error.AcceptTooSoon => setupFailed(case, "a cancel was refused as an early accept"),
        };
    }
    assert(filled == trip.cancels_fill);
    assert(real.share.cancels_in_flight == trip.cancels_fill);
}

/// Puts an accept, on a fresh loopback listener nobody connects to, in the slot kept for
/// accepts after `fillRing` and `fillCancels`, so every slot of the ring is in use, or on an
/// empty ring.
/// Returns the listener, which is never closed: the case trips while the accept still
/// waits on it, and the process ends.
pub fn fillAccept(real: anytype, case: trip.Case) linux.fd_t {
    comptime assert(@TypeOf(real) == *Real or @TypeOf(real) == *Epoll);
    assert(!armed);
    const in_flight_before = real.inFlight();
    assert(in_flight_before == send_slots_max + trip.cancels_fill or in_flight_before == 0);
    const flags = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
    const opened = linux.socket(linux.AF.INET, flags, 0);
    if (linux.errno(opened) != .SUCCESS) setupFailed(case, "no listener socket");
    const listener: linux.fd_t = @intCast(opened);
    // Port 0: the kernel picks a free one, so cases running at once never clash.
    const address: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f00_0001) };
    if (linux.errno(linux.bind(listener, @ptrCast(&address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
        setupFailed(case, "could not bind the listener");
    }
    if (linux.errno(linux.listen(listener, 1)) != .SUCCESS) setupFailed(case, "could not listen");
    const accept: cc.io.Operation = .{ .accept = .{ .listener = listener } };
    real.submit(.{ .id = slots_max, .operation = accept }) catch |err| switch (err) {
        error.QueueFull, error.SlotsKeptForAccepts => setupFailed(case, "the accepts' slot was taken"),
        error.CancelsFull => setupFailed(case, "a refusal only a cancel meets"),
        error.AcceptTooSoon => setupFailed(case, "an accept wait ran with no Backpressure"),
    };
    assert(real.inFlight() == in_flight_before + 1);
    assert(in_flight_before == 0 or real.free_count == 0);
    return listener;
}

/// The duplicate-id cases reuse `first_fill_id`, so exactly one slot must hold it, still in
/// flight: nothing has polled since `fillRing`, so its completion, if the kernel has posted
/// one, hasn't freed the slot. Without this, a fill that stopped handing out that id would
/// make the case fail as if the distinct-id check were missing (exit 2); this names the
/// real cause as a setup panic instead.
fn assertFirstFillInFlight(real: *const Real) void {
    assert(!armed);
    var holding: u32 = 0;
    var index: u32 = 0;
    while (index < real.slots.len) : (index += 1) {
        const slot = &real.slots[index];
        if (slot.in_use and slot.id == first_fill_id) {
            assert(slot.kind == .send);
            holding += 1;
        }
    }
    assert(index == real.slots.len);
    assert(holding == 1);
}

/// Makes the case's one call on the real type; nothing else runs while `armed` is set.
fn callReal(
    real: *Real,
    startup: *const cc.StartupAllocator,
    table: *connections.Table,
    call: trip.RealCall,
    accept_listener: linux.fd_t,
) RealResult {
    assert(armed);
    assert(child_calls == child_calls_armed);
    if (realCallPeer(call)) |peer| {
        const bytes = trip.real_send_bytes;
        // The duplicate cases reuse the first fill send's id, which is still in flight.
        const id: cc.io.OperationId = if (realCallDuplicatesId(call)) first_fill_id else send_peer_id;
        real.submit(.{ .id = id, .operation = .{ .send = .{ .peer = peer, .bytes = bytes } } }) catch |err| {
            switch (err) {
                error.QueueFull => return .{ .queue_full = true },
                error.SlotsKeptForAccepts => return .{ .slots_kept_for_accepts = true },
                error.CancelsFull => return .{ .cancels_full = true },
                error.AcceptTooSoon => return .{ .accept_too_soon = true },
            }
        };
        return .{};
    }
    switch (call) {
        .now_after_max, .now_fresh => {
            const clock_before = kernelClock();
            const reading = real.now();
            return .{ .reading = reading, .clock_before = clock_before, .clock_after = kernelClock() };
        },
        .submit_execute => {
            const execute: cc.io.Execute = .{ .statement = "select 1" };
            real.submit(.{ .id = send_peer_id, .operation = .{ .execute = execute } }) catch |err| switch (err) {
                error.QueueFull => return .{ .queue_full = true },
                error.SlotsKeptForAccepts => return .{ .slots_kept_for_accepts = true },
                error.CancelsFull => return .{ .cancels_full = true },
                error.AcceptTooSoon => return .{ .accept_too_soon = true },
            };
            return .{};
        },
        .init_running => {
            // Whatever init returns, returning at all means the startup check is missing,
            // and the caller exits with that. A ring set up here is leaked; the process
            // ends straight after.
            var late = Real.init(startup, table, linux.geteuid()) catch |err| switch (err) {
                error.RingUnavailable, error.RingResources, error.RingTooLarge => return .{},
            };
            late.deinit();
            return .{};
        },
        .accept_second, .accept_second_queue_full => return submitSecondAccept(real, accept_listener),
        .send_free,
        .send_free_stale_socket,
        .send_out_of_range,
        .send_free_slots_full,
        .send_free_queue_full,
        .send_duplicate_id_slots_full,
        .send_duplicate_id_queue_full,
        .send_peer,
        .send_slots_full,
        => unreachable, // realCallPeer named a peer for each of these.
    }
}

/// A second accept on `listener`, under an id no fill operation holds, so only the accept
/// limit can stop the call. Returns the refusal, if any, for the case's exit code.
fn submitSecondAccept(real: *Real, listener: linux.fd_t) RealResult {
    assert(armed);
    assert(listener >= 0);
    const accept: cc.io.Accept = .{ .listener = listener };
    real.submit(.{ .id = send_peer_id, .operation = .{ .accept = accept } }) catch |err| switch (err) {
        error.QueueFull => return .{ .queue_full = true },
        error.SlotsKeptForAccepts => return .{ .slots_kept_for_accepts = true },
        error.CancelsFull => return .{ .cancels_full = true },
        error.AcceptTooSoon => return .{ .accept_too_soon = true },
    };
    return .{};
}

/// A control's call must touch no allocator and leave the table as it was. The clock
/// control's reading is at or after the last and becomes the last. The send control's
/// completion comes back with its byte count and the far end reads the same bytes. The
/// send-share control returns SlotsKeptForAccepts with nothing changed, and every send already on
/// the ring still completes with its byte. Both send controls end with the ring empty and
/// closed, as `deinit` requires.
fn realControlHeld(
    real: *Real,
    table: *const connections.Table,
    before: *const RealBefore,
    call: trip.RealCall,
    result: RealResult,
    local: linux.fd_t,
    remote: linux.fd_t,
) bool {
    assert(!armed);
    assert(realCallAllowed(call));
    if (child_calls != child_calls_armed) return false;
    for (table.entries, before.entries, 0..) |entry, entry_before, index| {
        // A submitted send is counted on its peer's entry until its completion; nothing
        // else in any entry changes.
        var expected = entry_before;
        if (call == .send_peer and index == trip.real_peer_id) expected.sends_in_flight += 1;
        if (!std.meta.eql(entry, expected)) return false;
    }
    if (table.get(trip.real_peer_id).socket != local) return false;
    switch (call) {
        .now_fresh => {
            // Read between two kernel readings: a frozen or stale clock reads below the
            // first, a made-up one above the second.
            if (result.reading < result.clock_before or result.reading > result.clock_after) return false;
            if (result.clock_before <= before.last) return false;
            if (real.last != result.reading) return false;
            return real.inFlight() == 0 and real.submitted == 0;
        },
        .send_peer => if (!sendPeerHeld(real, before, result, remote)) return false,
        .send_slots_full => if (!slotsFullHeld(real, before, result, remote)) return false,
        .now_after_max,
        .submit_execute,
        .send_free,
        .send_free_stale_socket,
        .send_out_of_range,
        .send_free_slots_full,
        .send_free_queue_full,
        .send_duplicate_id_slots_full,
        .send_duplicate_id_queue_full,
        .init_running,
        .accept_second,
        .accept_second_queue_full,
        => unreachable, // Asserted allowed above.
    }
    if (real.inFlight() != 0 or real.completed != real.submitted) return false;
    real.deinit();
    return true;
}

/// The send control: one more submission, whose completion comes back under its id with
/// every byte sent, and the far end reads exactly those bytes.
fn sendPeerHeld(real: *Real, before: *const RealBefore, result: RealResult, remote: linux.fd_t) bool {
    assert(!armed);
    assert(before.in_flight == 0);
    if (result.queue_full or result.slots_kept_for_accepts or result.accept_too_soon or result.cancels_full) return false;
    if (real.submitted != before.submitted + 1) return false;
    if (real.last != before.last) return false;
    // `submit` hands the send to the kernel at once, unless the kernel refused for a moment.
    if (real.ring.sq_ready() != 0 and real.enters_deferred == 0) return false;
    var completions: [1]cc.io.Completion = undefined;
    if (drain(real, &completions) != 1) return false;
    if (completions[0].id != send_peer_id) return false;
    // The completion uncounted the send on its peer.
    if (real.table.get(trip.real_peer_id).sends_in_flight != 0) return false;
    const sent = switch (completions[0].result) {
        .send => |sent| sent catch return false,
        .execute, .accept, .receive, .cancel, .connect => return false,
    };
    if (sent != trip.real_send_bytes.len) return false;
    // One byte of room past the message, so a send that wrote extra bytes reads longer.
    var received: [trip.real_send_bytes.len + 1]u8 = undefined;
    const rc = linux.recvfrom(remote, &received, received.len, linux.MSG.DONTWAIT, null, null);
    if (linux.errno(rc) != .SUCCESS) return false;
    return std.mem.eql(u8, received[0..rc], trip.real_send_bytes);
}

/// The send-share control: SlotsKeptForAccepts with the counts, the free slots, the submission queue
/// and the clock unchanged; then every send already on the ring completes once, under the
/// id it was given, with its one byte, and the far end reads exactly those bytes.
fn slotsFullHeld(real: *Real, before: *const RealBefore, result: RealResult, remote: linux.fd_t) bool {
    assert(!armed);
    assert(before.in_flight == send_slots_max);
    if (!result.slots_kept_for_accepts or result.queue_full or result.accept_too_soon or result.cancels_full) return false;
    if (real.inFlight() != before.in_flight or real.free_count != before.free_count) return false;
    if (real.submitted != before.submitted or real.completed != before.completed) return false;
    if (real.ring.sq.sqe_tail != before.sqe_tail or real.last != before.last) return false;
    var completions: [send_slots_max]cc.io.Completion = undefined;
    // A full share of one-byte sends is more than the socketpair's buffer queues, so the far
    // end is read while the sends drain, and must end up holding exactly one byte for each.
    const read = drainReading(real, &completions, remote) orelse return false;
    if (read.completed != send_slots_max or read.bytes != send_slots_max) return false;
    var seen: [send_slots_max]bool = @splat(false);
    for (completions) |completion| {
        if (completion.id == 0 or completion.id > send_slots_max) return false;
        const index: u32 = @intCast(completion.id - 1);
        if (seen[index]) return false;
        seen[index] = true;
        const sent = switch (completion.result) {
            .send => |sent| sent catch return false,
            .execute, .accept, .receive, .cancel, .connect => return false,
        };
        if (sent != 1) return false;
    }
    return true;
}

/// What `drainReading` took: completions, and bytes read from the far end.
const Drained = struct { completed: u32, bytes: u32 };

/// As `drain`, but reads the far end between polls, so sends waiting for room in its
/// buffer go out, and reads it empty once every completion has come. Every byte read must
/// be the fill byte. Returns null when a read fails or reads anything else.
fn drainReading(real: *Real, completions: []cc.io.Completion, remote: linux.fd_t) ?Drained {
    assert(!armed);
    assert(completions.len > 0 and completions.len <= slots_max);
    var drained: Drained = .{ .completed = 0, .bytes = 0 };
    var empty: u32 = 0;
    var polls: u32 = 0;
    // Each poll either hands back at least one completion or counts as empty, so the loop
    // runs at most `completions.len + poll_attempts_max` times.
    while (drained.completed < completions.len and empty < poll_attempts_max) : (polls += 1) {
        assert(polls < slots_max + poll_attempts_max);
        drained.bytes += readFill(remote) orelse return null;
        const got = real.poll(completions[drained.completed..]);
        drained.completed += got;
        if (got > 0) continue;
        empty += 1;
        const pause: linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = linux.nanosleep(&pause, null);
    }
    // A completed send's bytes are already in the far end's buffer, at most one byte per
    // slot, so a bounded number of reads empties it; a read that finds nothing proves it.
    const reads_max: u32 = slots_max / far_end_read_bytes + 2;
    var reads: u32 = 0;
    var emptied = false;
    while (reads < reads_max) : (reads += 1) {
        const got = readFill(remote) orelse return null;
        if (got == 0) {
            emptied = true;
            break;
        }
        drained.bytes += got;
    }
    if (!emptied) return null;
    assert(reads < reads_max);
    assert(drained.completed <= completions.len);
    return drained;
}

/// Bytes one read of the far end takes at most.
const far_end_read_bytes: u32 = 4096;

/// Reads what the far end holds now, without waiting: the bytes read, 0 when it holds
/// none, or null on a read error, end of stream or a byte other than the fill byte.
fn readFill(remote: linux.fd_t) ?u32 {
    assert(!armed);
    assert(remote >= 0);
    var scratch: [far_end_read_bytes]u8 = undefined;
    const rc = linux.recvfrom(remote, &scratch, scratch.len, linux.MSG.DONTWAIT, null, null);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .AGAIN => return 0,
        else => return null,
    }
    if (rc == 0) return null; // Our end stays open until the case ends.
    if (!std.mem.allEqual(u8, scratch[0..rc], fill_byte)) return null;
    return @intCast(rc);
}

/// CLOCK_MONOTONIC read directly, in nanoseconds, for checking the real type's reading.
fn kernelClock() cc.io.Instant {
    var time: linux.timespec = undefined;
    const rc = linux.clock_gettime(.MONOTONIC, &time);
    // The real type reads this clock too; it stops the process when the read fails.
    assert(linux.errno(rc) == .SUCCESS);
    assert(time.sec >= 0 and time.nsec >= 0 and time.nsec < std.time.ns_per_s);
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

/// Polls until `completions` is full or `poll_attempts_max` polls come back empty, and
/// returns how many arrived.
pub fn drain(real: anytype, completions: []cc.io.Completion) u32 {
    comptime assert(@TypeOf(real) == *Real or @TypeOf(real) == *Epoll);
    assert(!armed);
    assert(completions.len > 0 and completions.len <= slots_max);
    var count: u32 = 0;
    var empty: u32 = 0;
    var polls: u32 = 0;
    // Each poll either hands back at least one completion or counts as empty, so the loop
    // runs at most `completions.len + poll_attempts_max` times.
    while (count < completions.len and empty < poll_attempts_max) : (polls += 1) {
        assert(polls < slots_max + poll_attempts_max);
        const got = real.poll(completions[count..]);
        count += got;
        if (got > 0) continue;
        empty += 1;
        // An interrupted sleep only shortens the pause; the count of empty polls bounds
        // the loop either way.
        const pause: linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = linux.nanosleep(&pause, null);
    }
    assert(count <= completions.len);
    assert(empty <= poll_attempts_max);
    return count;
}

const http_response = cc.live.http_response;

/// The buffer the writer writes into, and the bytes kept on each side of it in one array,
/// so a field can sit right next to the buffer without being in it.
const response_buffer_len: u32 = 96;
const response_margin: u32 = 16;
const response_storage_len: u32 = response_margin + response_buffer_len + response_margin;
/// Where in the buffer an inside field or body is placed: past the whole head a control
/// writes, so where a mutation leaves only the copy's check, the field is still intact
/// when its own copy comes and the copy's check, not a garbled field, stops the call.
const response_inside_at: u32 = 64;
/// What every byte of the array holds before a case places its fields.
const response_fill: u8 = '~';
/// The most header fields a case sends.
const response_headers_len: u32 = 3;
const response_name = "X-Case";
const response_value = "trip";
const response_body = "body";
/// What a control must write, spelled out by hand rather than built by the writer.
const response_expected = "HTTP/1.1 200 OK\r\nX-Case: trip\r\nContent-Length: 4\r\n\r\nbody";
const response_expected_empty = "HTTP/1.1 200 OK\r\nX-Case: trip\r\nContent-Length: 0\r\n\r\n";

comptime {
    assert(response_buffer_len <= cc.constants.http_response_size_max);
    // An inside field fits the buffer after the place it starts, and starts past the head.
    assert(response_inside_at >= response_expected_empty.len);
    assert(response_inside_at + response_name.len <= response_buffer_len);
    assert(response_inside_at + response_value.len <= response_buffer_len);
    assert(response_inside_at + response_body.len <= response_buffer_len);
    // The adjacent control's value and name fit before the buffer, and its body after it;
    // the straddling name has room past the buffer's end.
    assert(response_value.len + response_name.len <= response_margin);
    assert(response_body.len <= response_margin);
    assert(response_name.len - 1 <= response_margin);
    // Both controls' responses fit the buffer, with room to spare after them, so a write
    // past the response's end would show.
    assert(response_expected.len < response_buffer_len);
    assert(response_expected_empty.len < response_buffer_len);
    // The fill byte is in none of the bytes a case places, so a moved field would show.
    assert(std.mem.findScalar(u8, response_name ++ response_value ++ response_body, response_fill) == null);
}

/// Whether the writer allows `call`: the controls. The cases file says the same through
/// each case's outcome, and the comptime block at the top checks the two agree.
fn responseCallAllowed(call: trip.ResponseCall) bool {
    const allowed = switch (call) {
        .outside, .adjacent, .empty_body_inside => true,
        .body_inside,
        .body_inside_head,
        .body_straddles_start,
        .name_inside,
        .name_straddles_end,
        .value_inside,
        .name_inside_refused,
        .value_inside_refused,
        .value_inside_second_refused,
        => false,
    };
    // A control writes one plain GET response with one field: a refused field or an
    // omitted body would make its exact-output check test something other than placement.
    assert(!allowed or responseHeaderCount(call) == 1);
    assert(!allowed or call != .body_inside_head);
    return allowed;
}

/// The header fields a case sends: one, or for a `_refused` case the field (or fields) it
/// places and then the refused one.
fn responseHeaderCount(call: trip.ResponseCall) u32 {
    const count: u32 = switch (call) {
        .name_inside_refused, .value_inside_refused => 2,
        .value_inside_second_refused => 3,
        else => 1,
    };
    // A refused field ends the list, so it comes after a field the case placed.
    const refused = std.mem.endsWith(u8, @tagName(call), "_refused");
    assert(refused == (count > 1));
    assert(count <= response_headers_len);
    return count;
}

/// Places the case's body, name and value in `storage` (inside the buffer, across an edge,
/// next to it, or not at all) and returns the response that names them. `headers` holds
/// the fields.
fn responseFor(
    call: trip.ResponseCall,
    storage: *[response_storage_len]u8,
    headers: *[response_headers_len]http_response.Header,
) http_response.Response {
    assert(!armed);
    const buffer_end = response_margin + response_buffer_len;
    const inside: []u8 = storage[response_margin + response_inside_at .. buffer_end];
    const placed: u32 = if (call == .value_inside_second_refused) 1 else 0;
    headers.* = @splat(.{ .name = response_name, .value = response_value });
    const count = responseHeaderCount(call);
    // Refused: the writer sets Connection itself.
    if (count > 1) headers[count - 1] = .{ .name = "Connection", .value = "close" };
    var body: []const u8 = response_body;
    switch (call) {
        .body_inside, .body_inside_head => body = place(inside, response_body),
        // If the checks miss it, the head overwrites the body's bytes inside the buffer
        // before the body is copied; nothing checks a body's bytes, so the write returns.
        .body_straddles_start => body = place(storage[response_margin - 1 ..], response_body),
        .name_inside, .name_inside_refused => headers[0].name = place(inside, response_name),
        // On the buffer's last byte, far past the head, so the name is intact when its
        // copy comes: a straddle at the start would be garbled into a non-token by the
        // status line, and the token assertion, not an overlap check, would stop it.
        .name_straddles_end => headers[0].name = place(storage[buffer_end - 1 ..], response_name),
        .value_inside, .value_inside_refused, .value_inside_second_refused => {
            headers[placed].value = place(inside, response_value);
        },
        .outside => {},
        .adjacent => {
            const start = response_margin - response_name.len;
            headers[0].name = place(storage[start..], response_name);
            headers[0].value = place(storage[start - response_value.len ..], response_value);
            body = place(storage[buffer_end..], response_body);
        },
        .empty_body_inside => body = inside[0..0],
    }
    // Wherever they sit, the fields hold the same bytes, so only their place differs.
    assert(std.mem.eql(u8, headers[placed].name, response_name));
    assert(std.mem.eql(u8, headers[placed].value, response_value));
    assert(body.len == 0 or std.mem.eql(u8, body, response_body));
    return .{
        .status = .ok,
        .headers = headers[0..count],
        .body = body,
        .omit_body = call == .body_inside_head,
    };
}

/// Copies `bytes` to the start of `at` and returns the copy.
fn place(at: []u8, bytes: []const u8) []const u8 {
    assert(bytes.len > 0);
    assert(bytes.len <= at.len);
    @memcpy(at[0..bytes.len], bytes);
    return at[0..bytes.len];
}

/// Ends startup (the writer runs after it, and never allocates), places the case's fields,
/// and writes one response into the buffer in the middle of the array.
fn runResponseCase(startup: *cc.StartupAllocator, call: trip.ResponseCall, case: trip.Case) noreturn {
    assert(startup.bytes_live == 0);
    assert(startup.phase == .startup);
    startup.finishStartup();

    var storage: [response_storage_len]u8 = @splat(response_fill);
    var headers: [response_headers_len]http_response.Header = undefined;
    const response = responseFor(call, &storage, &headers);
    const buffer: []u8 = storage[response_margin..][0..response_buffer_len];
    const before: [response_storage_len]u8 = storage;

    child_calls_armed = child_calls;
    armed = true;
    const result = http_response.write(buffer, response);
    armed = false;

    if (case.trips) {
        std.debug.print("startup_trip: {s} returned without tripping: the check is missing\n", .{case.name});
        std.process.exit(exit_not_tripped);
    }
    if (!responseControlHeld(&storage, &before, call, result)) {
        std.debug.print("startup_trip: {s} control failed: result={any} child calls={d}\n", .{
            case.name, result, child_calls - child_calls_armed,
        });
        std.process.exit(exit_control_failed);
    }
    std.process.exit(trip.exit_finished);
}

/// A control's write must touch no allocator, return the exact response's length, put
/// exactly that response at the buffer's start, and leave every other byte of the array as
/// it was: nothing past the response's end, nothing outside the buffer, no field moved.
fn responseControlHeld(
    storage: *const [response_storage_len]u8,
    before: *const [response_storage_len]u8,
    call: trip.ResponseCall,
    result: http_response.Error!u32,
) bool {
    assert(!armed);
    assert(responseCallAllowed(call));
    if (child_calls != child_calls_armed) return false;
    const expected: []const u8 = switch (call) {
        .outside, .adjacent => response_expected,
        .empty_body_inside => response_expected_empty,
        else => unreachable, // responseCallAllowed: the comptime block admits only these.
    };
    const written = result catch return false;
    if (written != expected.len) return false;
    const end = response_margin + written;
    if (!std.mem.eql(u8, storage[response_margin..end], expected)) return false;
    if (!std.mem.eql(u8, storage[0..response_margin], before[0..response_margin])) return false;
    return std.mem.eql(u8, storage[end..], before[end..]);
}

/// The in-place buffer: the fixed room, then the body exactly to the buffer's end. Each
/// side keeps `response_margin` bytes of the array, so a write outside the buffer shows.
const in_place_buffer_len: u32 = http_response.head_room + response_body.len;
const in_place_storage_len: u32 = response_margin + in_place_buffer_len + response_margin;

comptime {
    assert(in_place_buffer_len <= cc.constants.http_response_size_max);
    // The offset-past-room case's body is one byte shorter than the control's, so the
    // body has at least one byte to lose.
    assert(response_body.len >= 1);
    // The control's whole head fits even the inside control's room, one byte short of the
    // fixed one, so only the bounds under test can stop a case, never ResponseTooLarge.
    assert(response_expected.len - response_body.len < http_response.head_room - 1);
    // The fill byte is in none of the bytes the control writes, so a moved byte would show.
    assert(std.mem.findScalar(u8, response_expected, response_fill) == null);
    // Each trip case breaks exactly one precondition, a bound or a value outside the
    // buffer, and a control breaks none. Checked here once for every call, not again in
    // each run.
    for (std.enums.values(trip.InPlaceCall)) |call| {
        const broken = inPlaceBoundsBroken(inPlaceShape(call));
        const field_inside = if (inPlaceFieldAt(call)) |at| @intFromBool(at.inside()) else 0;
        assert(broken + field_inside == @intFromBool(!inPlaceCallAllowed(call)));
    }
    // The room case's value lies wholly inside the room, `response_margin` bytes clear of
    // the body; the controls' values fit the margins either side of the buffer; and the
    // value's bytes, lowercase letters, also make a valid name, so only the overlap check can refuse a field.
    assert(http_response.head_room >= 2 * response_margin + response_value.len);
    assert(response_value.len <= response_margin);
    for (response_value) |byte| assert(std.ascii.isLower(byte));
}

/// Whether the in-place writer allows `call`: the controls. The cases file says the same
/// through each case's outcome, and the comptime block at the top checks the two agree.
fn inPlaceCallAllowed(call: trip.InPlaceCall) bool {
    const allowed = switch (call) {
        .exact_fit, .empty_at_buffer_end, .inside_bounds => true,
        .value_before_buffer, .value_after_buffer => true,
        .offset_past_room,
        .body_past_end,
        .offset_past_buffer,
        .value_in_room,
        .value_in_body,
        .value_straddles_end,
        .name_in_body,
        => false,
    };
    const shape = inPlaceShape(call);
    // A control's body is the whole fixed body or none, so its exact output is known.
    assert(!allowed or shape.body_len == 0 or shape.body_len == response_body.len);
    // A control's room is never larger than the fixed one.
    assert(!allowed or shape.body_offset <= http_response.head_room);
    return allowed;
}

/// The buffer length, body offset and body length an in-place case passes.
const InPlaceShape = struct { buffer_len: u32, body_offset: u32, body_len: u32 };

/// Each trip case is one byte past exactly one bound and meets the other two; the exact-fit
/// and empty controls meet each bound they touch exactly, and the inside control sits one
/// byte inside both the room and the buffer's end.
fn inPlaceShape(call: trip.InPlaceCall) InPlaceShape {
    const room = http_response.head_room;
    const body: u32 = response_body.len;
    const full = in_place_buffer_len;
    const shape: InPlaceShape = switch (call) {
        .offset_past_room => .{ .buffer_len = full, .body_offset = room + 1, .body_len = body - 1 },
        .body_past_end => .{ .buffer_len = full, .body_offset = room, .body_len = body + 1 },
        .offset_past_buffer => .{ .buffer_len = room - 1, .body_offset = room, .body_len = 0 },
        .exact_fit,
        .value_in_room,
        .value_in_body,
        .value_straddles_end,
        .name_in_body,
        .value_before_buffer,
        .value_after_buffer,
        => .{ .buffer_len = full, .body_offset = room, .body_len = body },
        .empty_at_buffer_end => .{ .buffer_len = room, .body_offset = room, .body_len = 0 },
        .inside_bounds => .{ .buffer_len = full, .body_offset = room - 1, .body_len = body },
    };
    assert(shape.buffer_len <= full);
    assert(shape.body_offset <= room + 1);
    return shape;
}

/// Where an in-place case puts its header field: which of the field's two slices moves,
/// and where its bytes start in the storage array (whose buffer starts at
/// `response_margin`). The other cases pass the fixed name and value, outside the array.
const FieldAt = struct {
    field: enum { name, value },
    start: u32,
    len: u32,

    /// Whether the field shares a byte with the full-size buffer.
    fn inside(at: FieldAt) bool {
        const buffer_end: u32 = response_margin + in_place_buffer_len;
        assert(at.len > 0);
        assert(at.start + at.len <= in_place_storage_len);
        return at.start < buffer_end and response_margin < at.start + at.len;
    }
};

fn inPlaceFieldAt(call: trip.InPlaceCall) ?FieldAt {
    const len: u32 = response_value.len;
    // Where the room ends and the body begins, in the storage array.
    const body_start: u32 = response_margin + http_response.head_room;
    const buffer_end: u32 = response_margin + in_place_buffer_len;
    const at: ?FieldAt = switch (call) {
        // The last bytes of the room but `response_margin`: where the head is moved up to.
        .value_in_room => .{ .field = .value, .start = body_start - response_margin - len, .len = len },
        .value_in_body => .{ .field = .value, .start = body_start, .len = len },
        .name_in_body => .{ .field = .name, .start = body_start, .len = len },
        .value_straddles_end => .{ .field = .value, .start = buffer_end - 1, .len = len },
        .value_before_buffer => .{ .field = .value, .start = response_margin - len, .len = len },
        .value_after_buffer => .{ .field = .value, .start = buffer_end, .len = len },
        .offset_past_room,
        .body_past_end,
        .offset_past_buffer,
        .exact_fit,
        .empty_at_buffer_end,
        .inside_bounds,
        => null,
    };
    // Only a full-size buffer has the room and the body these places are counted from.
    assert(at == null or inPlaceShape(call).buffer_len == in_place_buffer_len);
    assert(at == null or at.?.start + at.?.len <= in_place_storage_len);
    return at;
}

/// How many of `writeInPlace`'s three preconditions `shape` breaks: the offset at most the
/// room, the offset inside the buffer, the body inside the buffer after the offset.
fn inPlaceBoundsBroken(shape: InPlaceShape) u32 {
    assert(shape.buffer_len <= in_place_buffer_len);
    const room_ok = shape.body_offset <= http_response.head_room;
    const offset_ok = shape.body_offset <= shape.buffer_len;
    // The writer computes the room left only once the offset is inside, so does this.
    const fits = offset_ok and shape.body_len <= shape.buffer_len - shape.body_offset;
    const broken: u32 = @as(u32, @intFromBool(!room_ok)) + @intFromBool(!offset_ok) +
        @intFromBool(offset_ok and !fits);
    assert(broken <= 3);
    return broken;
}

/// Ends startup (the writer runs after it, and never allocates), renders the body after
/// the room, and writes one in-place response into the buffer in the middle of the array.
fn runInPlaceCase(startup: *cc.StartupAllocator, call: trip.InPlaceCall, case: trip.Case) noreturn {
    assert(startup.bytes_live == 0);
    assert(startup.phase == .startup);
    startup.finishStartup();

    const shape = inPlaceShape(call);
    var storage: [in_place_storage_len]u8 = @splat(response_fill);
    const buffer: []u8 = storage[response_margin..][0..shape.buffer_len];
    // The body as a page renders it, right after the room, wherever it fits the buffer.
    if (shape.body_len > 0 and shape.body_offset + shape.body_len <= shape.buffer_len) {
        @memcpy(buffer[shape.body_offset..][0..shape.body_len], response_body[0..shape.body_len]);
    }
    var name: []const u8 = response_name;
    var value: []const u8 = response_value;
    if (inPlaceFieldAt(call)) |at| {
        // The value's bytes, wherever the case puts the field, over the body if it is there.
        const bytes = storage[at.start..][0..at.len];
        @memcpy(bytes, response_value);
        switch (at.field) {
            .name => name = bytes,
            .value => value = bytes,
        }
    }
    const headers = [_]http_response.Header{.{ .name = name, .value = value }};
    const response: http_response.InPlace = .{
        .status = .ok,
        .headers = &headers,
        .body_offset = shape.body_offset,
        .body_len = shape.body_len,
    };
    // A control's expected output is a plain GET response without Connection: close.
    assert(!response.omit_body and !response.close);
    const before: [in_place_storage_len]u8 = storage;

    child_calls_armed = child_calls;
    armed = true;
    const result = http_response.writeInPlace(buffer, response);
    armed = false;

    if (case.trips) {
        std.debug.print("startup_trip: {s} returned without tripping: the check is missing\n", .{case.name});
        std.process.exit(exit_not_tripped);
    }
    if (!inPlaceControlHeld(&storage, &before, shape, result)) {
        std.debug.print("startup_trip: {s} control failed: result={any} child calls={d}\n", .{
            case.name, result, child_calls - child_calls_armed,
        });
        std.process.exit(exit_control_failed);
    }
    std.process.exit(trip.exit_finished);
}

/// A control's write must touch no allocator and return exactly the head and body (the head
/// alone for the empty body) as one slice of the buffer, ending where the body ends; the
/// body and every byte outside the buffer must be as they were.
fn inPlaceControlHeld(
    storage: *const [in_place_storage_len]u8,
    before: *const [in_place_storage_len]u8,
    shape: InPlaceShape,
    result: http_response.Error![]const u8,
) bool {
    assert(inPlaceBoundsBroken(shape) == 0);
    assert(shape.body_len == 0 or shape.body_len == response_body.len);
    if (child_calls != child_calls_armed) return false;
    const expected: []const u8 =
        if (shape.body_len == 0) response_expected_empty else response_expected;
    const slice = result catch return false;
    if (!std.mem.eql(u8, slice, expected)) return false;
    // The slice lies in the buffer and ends exactly where the body ends.
    const buffer_start = @intFromPtr(storage) + response_margin;
    const body_end = buffer_start + shape.body_offset + shape.body_len;
    if (@intFromPtr(slice.ptr) + slice.len != body_end) return false;
    // The body and everything after it, and the margin before the buffer, are untouched.
    const body_start = response_margin + shape.body_offset;
    if (!std.mem.eql(u8, storage[body_start..], before[body_start..])) return false;
    return std.mem.eql(u8, storage[0..response_margin], before[0..response_margin]);
}

pub const Sim = cc.io.sim.Sim;
/// Any seed works: the simulator cases run at a zero fault rate, so every send completes
/// in full whatever the seed draws.
const sim_seed: u64 = 0x5eed;
/// The bytes the simulator's send control sends.
pub const sim_send_bytes = "startup_trip sim";

/// Whether the simulator allows `call`: the controls, the two sends to the entry in use.
/// The cases file says the same through each case's outcome, and the comptime block at the
/// top checks the two agree.
fn simCallAllowed(call: trip.SimCall) bool {
    const allowed = switch (call) {
        .send_peer, .send_queue_full => true,
        .send_stale,
        .send_free,
        .send_out_of_range,
        .send_stale_queue_full,
        .send_no_table,
        .send_duplicate_id_slots_full,
        .send_duplicate_id_queue_full,
        .complete_released,
        .accept_second,
        .accept_second_queue_full,
        => false,
    };
    // A case that names a dead peer is never allowed; the controls name the entry in use.
    assert(!allowed or simCallPeer(call) == trip.sim_peer_index);
    // Of the cases that fill every slot, only the queue-full control is allowed.
    assert(!allowed or !simCallFillsSlots(call) or call == .send_queue_full);
    return allowed;
}

/// The peer each case's send names. Every entry was handed out first under generation 0;
/// the reused entry was released once and taken again, so its first id is stale, and the
/// free entry was released once, so the id the next acquire would hand out carries
/// generation 1.
fn simCallPeer(call: trip.SimCall) cc.io.PeerId {
    const peer: cc.io.PeerId = switch (call) {
        .send_stale, .send_stale_queue_full => @bitCast(connections.IdParts{
            .index = trip.sim_reused_index,
            .generation = 0,
        }),
        .send_free => @bitCast(connections.IdParts{ .index = trip.sim_free_index, .generation = 1 }),
        .send_out_of_range => trip.sim_table_size,
        .send_peer,
        .send_queue_full,
        .send_no_table,
        .send_duplicate_id_slots_full,
        .send_duplicate_id_queue_full,
        .complete_released,
        .accept_second,
        .accept_second_queue_full,
        => trip.sim_peer_index,
    };
    const parts: connections.IdParts = @bitCast(peer);
    assert(parts.index <= trip.sim_table_size);
    // Far below the simulator's own limit, so only the table's check can refuse it.
    assert(parts.index < cc.constants.http_connections_max);
    return peer;
}

/// Whether the case fills every slot before its call: one trip case and one control, which
/// differ only in the peer they name.
fn simCallFillsSlots(call: trip.SimCall) bool {
    const fills = call == .send_stale_queue_full or call == .send_queue_full or
        call == .send_duplicate_id_queue_full or call == .accept_second_queue_full;
    // Each filling case's send is a send, so the fill's slots are what it meets.
    assert(!fills or call != .complete_released);
    assert(!fills or simCallPeer(call) <= trip.sim_table_size);
    return fills;
}

/// Whether the case fills only the slots a send may take before its call, leaving the
/// slots kept back from sends free, so a send meets SlotsKeptForAccepts but not QueueFull.
fn simCallFillsSendShare(call: trip.SimCall) bool {
    const fills = call == .send_duplicate_id_slots_full;
    // Never both fills, and never a control.
    assert(!fills or !simCallFillsSlots(call));
    assert(!fills or (call != .send_peer and call != .send_queue_full));
    return fills;
}

/// The fake socket each simulator entry holds. The simulator never touches a socket, so
/// any distinct numbers do.
fn simSocket(index: u32) connections.Socket {
    assert(index < trip.sim_table_size);
    return 10 + @as(connections.Socket, @intCast(index));
}

/// The state a simulator control's call must leave as it was, or change as it says.
const SimBefore = struct {
    entries: [trip.sim_table_size]Entry,
    in_flight: u32,
    submitted: u64,
};

/// Builds the `sim_table_size`-entry table during startup, ends startup, attaches the table
/// to a simulator, prepares what the case needs (every slot filled, or an entry released
/// under a send), and makes the case's one call.
fn runSimCase(startup: *cc.StartupAllocator, call: trip.SimCall, case: trip.Case) noreturn {
    assert(startup.bytes_live == 0);
    assert(startup.phase == .startup);
    var table = simTable(startup, case);
    startup.finishStartup();
    table.assertInvariants();
    assert(table.count() == trip.sim_table_size - 1);
    assert(table.entries[trip.sim_free_index].state == .free);

    var sim = Sim.init(sim_seed, 0);
    if (call != .send_no_table) sim.attachTable(&table);
    if (simCallFillsSlots(call)) fillSim(&sim, case, slots_max);
    if (simCallFillsSendShare(call)) fillSim(&sim, case, send_slots_max);
    if (call == .accept_second) firstAcceptSim(&sim, case);
    // Checked before the call is armed, so a broken setup can't pass as a trip: a second
    // accept meets exactly one already in flight.
    const second_accept = call == .accept_second or call == .accept_second_queue_full;
    assert(!second_accept or sim.share.accepts_in_flight == 1);
    if (call == .complete_released) releaseUnderSend(&sim, &table, case);

    var before: SimBefore = undefined;
    @memcpy(&before.entries, table.entries);
    before.in_flight = sim.in_flight;
    before.submitted = sim.submitted;

    child_calls_armed = child_calls;
    armed = true;
    const refusal = callSim(&sim, call);
    armed = false;

    if (case.trips) {
        std.debug.print("startup_trip: {s} returned without tripping: the check is missing\n", .{case.name});
        std.process.exit(exit_not_tripped);
    }
    if (!simControlHeld(&sim, &table, &before, call, refusal)) {
        std.debug.print("startup_trip: {s} control failed: in flight={d} submitted={d} child calls={d}\n", .{
            case.name, sim.in_flight, sim.submitted, child_calls - child_calls_armed,
        });
        std.process.exit(exit_control_failed);
    }
    std.process.exit(trip.exit_finished);
}

/// The simulator cases' table: every entry handed out under generation 0, then the reused
/// entry released and taken straight back (the free stack hands back the entry released
/// last) under generation 1, then the free entry released.
pub fn simTable(startup: *cc.StartupAllocator, case: trip.Case) connections.Table {
    assert(startup.phase == .startup);
    var table = connections.Table.init(startup.allocator(), trip.sim_table_size) catch |err| switch (err) {
        error.OutOfMemory => setupFailed(case, "could not allocate the table"),
    };
    var index: u32 = 0;
    while (index < trip.sim_table_size) : (index += 1) {
        const id = table.acquire(simSocket(index)) catch |err| switch (err) {
            error.TableFull => setupFailed(case, "found the table full"),
        };
        assert(id == index);
    }
    assert(index == trip.sim_table_size);
    // Closing first, as the state machine frees an entry. Nothing has been sent yet, so
    // nothing holds either release back.
    table.setState(trip.sim_reused_index, .closing);
    _ = table.release(trip.sim_reused_index) catch |err| switch (err) {
        error.OperationsInFlight => setupFailed(case, "found a send counted on the entry to reuse"),
    };
    const again = table.acquire(simSocket(trip.sim_reused_index)) catch |err| switch (err) {
        error.TableFull => setupFailed(case, "found the table full on reuse"),
    };
    const parts: connections.IdParts = @bitCast(again);
    assert(parts.index == trip.sim_reused_index and parts.generation == 1);
    table.setState(trip.sim_free_index, .closing);
    _ = table.release(trip.sim_free_index) catch |err| switch (err) {
        error.OperationsInFlight => setupFailed(case, "found a send counted on the entry to free"),
    };
    assert(table.count() == trip.sim_table_size - 1);
    return table;
}

/// Fills `count` slots before the call: a one-byte send to the entry in use in each slot a
/// send may take, then, when `count` is every slot, a cancel of each of the `cancels_fill`
/// entries from `sim_cancel_first` in each slot kept for cancels and an accept in each slot
/// kept for accepts, so the next submission of any kind meets a full queue. With `count`
/// equal to the sends' share, the next send meets SlotsKeptForAccepts and the queue still
/// has room.
fn fillSim(sim: *Sim, case: trip.Case, count: u32) void {
    assert(!armed);
    assert(sim.in_flight == 0);
    assert(count == slots_max or count == send_slots_max);
    var filled: u32 = 0;
    while (filled < count) : (filled += 1) {
        const cancels_end = send_slots_max + trip.cancels_fill;
        const operation: cc.io.Operation = if (filled < send_slots_max)
            .{ .send = .{ .peer = trip.sim_peer_index, .bytes = &.{fill_byte} } }
        else if (filled < cancels_end)
            .{ .cancel = .{ .peer = trip.sim_cancel_first + (filled - send_slots_max) } }
        else
            .{ .accept = .{ .listener = fill_listener } };
        sim.submit(.{ .id = first_fill_id + filled, .operation = operation }) catch |err| switch (err) {
            error.QueueFull, error.SlotsKeptForAccepts => setupFailed(case, "the simulator filled early"),
            error.CancelsFull => setupFailed(case, "a refusal only a cancel meets"),
            error.AcceptTooSoon => setupFailed(case, "the fill was refused as an early accept"),
        };
    }
    assert(filled == count);
    assert(sim.in_flight == count);
    assert(sim.sends_in_flight == send_slots_max);
}

/// Puts one accept in flight on an otherwise empty simulator, under the id the fill gives
/// the slot kept for accepts, so the case's second accept meets nothing but the limit.
fn firstAcceptSim(sim: *Sim, case: trip.Case) void {
    assert(!armed);
    assert(sim.in_flight == 0);
    const accept: cc.io.Operation = .{ .accept = .{ .listener = fill_listener } };
    sim.submit(.{ .id = first_fill_id + send_slots_max, .operation = accept }) catch |err| switch (err) {
        error.QueueFull, error.SlotsKeptForAccepts => setupFailed(case, "the simulator refused the first accept"),
        error.CancelsFull => setupFailed(case, "a refusal only a cancel meets"),
        error.AcceptTooSoon => setupFailed(case, "an accept wait ran with no Backpressure"),
    };
    assert(sim.in_flight == 1);
    assert(sim.share.accepts_in_flight == 1);
}

/// Sends to the entry in use, then clears the entry's count by hand and releases it, as a
/// table that forgot the send would, and ticks until the send is due. The poll the case
/// makes then completes a send whose entry is gone.
fn releaseUnderSend(sim: *Sim, table: *connections.Table, case: trip.Case) void {
    assert(!armed);
    assert(sim.in_flight == 0);
    const send: cc.io.Send = .{ .peer = trip.sim_peer_index, .bytes = sim_send_bytes };
    sim.submit(.{ .id = send_peer_id, .operation = .{ .send = send } }) catch |err| switch (err) {
        error.QueueFull, error.SlotsKeptForAccepts => setupFailed(case, "the simulator was full"),
        error.CancelsFull => setupFailed(case, "a refusal only a cancel meets"),
        error.AcceptTooSoon => setupFailed(case, "a send was refused as an early accept"),
    };
    table.entries[trip.sim_peer_index].sends_in_flight = 0;
    table.setState(trip.sim_peer_index, .closing);
    _ = table.release(trip.sim_peer_index) catch |err| switch (err) {
        error.OperationsInFlight => setupFailed(case, "the cleared entry still refused to release"),
    };
    var ticks: u32 = 0;
    while (ticks <= cc.constants.sim_completion_delay_ticks_max) : (ticks += 1) sim.tick();
    assert(sim.in_flight == 1);
    assert(table.lookup(trip.sim_peer_index) == null);
}

/// How the simulator answered the case's call.
const SimRefusal = enum { none, queue_full, slots_kept_for_accepts, cancels_full, accept_too_soon };

/// Makes the case's one call, a send or (for `complete_released`) a poll; nothing else
/// runs while `armed` is set. Returns which refusal, if any, the simulator gave a send.
fn callSim(sim: *Sim, call: trip.SimCall) SimRefusal {
    assert(armed);
    assert(child_calls == child_calls_armed);
    if (call == .complete_released) {
        var completions: [1]cc.io.Completion = undefined;
        _ = sim.poll(&completions);
        return .none;
    }
    if (call == .accept_second or call == .accept_second_queue_full) {
        // An id no fill operation holds, so only the accept limit can stop the call.
        const accept: cc.io.Operation = .{ .accept = .{ .listener = fill_listener } };
        sim.submit(.{ .id = send_peer_id, .operation = accept }) catch |err| switch (err) {
            error.QueueFull => return .queue_full,
            error.SlotsKeptForAccepts => return .slots_kept_for_accepts,
            error.CancelsFull => return .cancels_full,
            error.AcceptTooSoon => return .accept_too_soon,
        };
        return .none;
    }
    // The duplicate cases reuse the first fill send's id, which is still in flight.
    const duplicates = call == .send_duplicate_id_queue_full or call == .send_duplicate_id_slots_full;
    const id: cc.io.OperationId = if (duplicates) first_fill_id else send_peer_id;
    const send: cc.io.Send = .{ .peer = simCallPeer(call), .bytes = sim_send_bytes };
    sim.submit(.{ .id = id, .operation = .{ .send = send } }) catch |err| switch (err) {
        error.QueueFull => return .queue_full,
        error.SlotsKeptForAccepts => return .slots_kept_for_accepts,
        error.CancelsFull => return .cancels_full,
        error.AcceptTooSoon => return .accept_too_soon,
    };
    return .none;
}

/// A control's send must touch no allocator and change no entry but its peer's count. The
/// send control's send is counted, the entry refuses to release meanwhile and changes
/// nothing, and the send completes under its id with every byte, uncounted. The queue-full
/// control returns QueueFull with nothing changed, and every send already in flight still
/// completes once, under its id, with its byte.
fn simControlHeld(
    sim: *Sim,
    table: *connections.Table,
    before: *const SimBefore,
    call: trip.SimCall,
    refusal: SimRefusal,
) bool {
    assert(!armed);
    assert(simCallAllowed(call));
    if (child_calls != child_calls_armed) return false;
    const peer = simCallPeer(call);
    for (table.entries, before.entries, 0..) |entry, entry_before, index| {
        var expected = entry_before;
        if (call == .send_peer and index == trip.sim_peer_index) expected.sends_in_flight += 1;
        if (!std.meta.eql(entry, expected)) return false;
    }
    switch (call) {
        .send_peer => {
            if (refusal != .none) return false;
            if (sim.submitted != before.submitted + 1 or sim.in_flight != 1) return false;
            // Closing first, so only the send in flight can hold the release back.
            table.setState(peer, .closing);
            const held = table.get(peer).*;
            if (table.release(peer)) |_| return false else |err| switch (err) {
                error.OperationsInFlight => {},
            }
            if (!std.meta.eql(held, table.get(peer).*)) return false;
            var completions: [1]cc.io.Completion = undefined;
            if (drainSim(sim, &completions) != 1) return false;
            if (completions[0].id != send_peer_id) return false;
            const sent = switch (completions[0].result) {
                .send => |sent| sent catch return false,
                .execute, .accept, .receive, .cancel, .connect => return false,
            };
            if (sent != sim_send_bytes.len) return false;
        },
        .send_queue_full => if (!simQueueFullHeld(sim, table, before, refusal)) return false,
        .send_stale,
        .send_free,
        .send_out_of_range,
        .send_stale_queue_full,
        .send_no_table,
        .send_duplicate_id_slots_full,
        .send_duplicate_id_queue_full,
        .complete_released,
        .accept_second,
        .accept_second_queue_full,
        => unreachable, // Asserted allowed above.
    }
    // Every send has completed and been uncounted on its entry.
    if (table.get(peer).sends_in_flight != 0) return false;
    return sim.in_flight == 0 and sim.completed == sim.submitted;
}

/// The simulator's queue-full control: QueueFull with the counts unchanged; then every
/// operation the fill put in completes once, under its id, as it was filled: a send of its
/// one byte in each slot a send may take, an accept after them, whose arrival takes the
/// free entry and leaves it in use, so the table is full.
fn simQueueFullHeld(sim: *Sim, table: *const connections.Table, before: *const SimBefore, refusal: SimRefusal) bool {
    assert(!armed);
    assert(table.count() == trip.sim_table_size - 1);
    assert(before.in_flight == slots_max);
    if (refusal != .queue_full) return false;
    if (sim.in_flight != before.in_flight or sim.submitted != before.submitted) return false;
    var completions: [slots_max]cc.io.Completion = undefined;
    if (drainSim(sim, &completions) != slots_max) return false;
    var seen: [slots_max]bool = @splat(false);
    for (completions) |completion| {
        if (completion.id == 0 or completion.id > slots_max) return false;
        const index: u32 = @intCast(completion.id - 1);
        if (seen[index]) return false;
        seen[index] = true;
        const filled_send = index < send_slots_max;
        const filled_cancel = !filled_send and index < send_slots_max + trip.cancels_fill;
        switch (completion.result) {
            .send => |sent| {
                if (!filled_send) return false;
                if ((sent catch return false) != 1) return false;
            },
            // Nothing is in flight to the cancelled entries, so each cancel reaches nothing.
            .cancel => |reached| if (!filled_cancel or reached != 0) return false,
            .accept => |accepted| {
                if (filled_send or filled_cancel) return false;
                // The one free entry takes the arrival, under a generation past the one
                // it was released under, and the id names it as live.
                const peer = accepted catch return false;
                const parts: connections.IdParts = @bitCast(peer);
                if (parts.index != trip.sim_free_index) return false;
                if (table.lookup(peer) == null) return false;
            },
            .execute, .receive, .connect => return false,
        }
    }
    return sim.sends_in_flight == 0 and table.count() == trip.sim_table_size;
}

/// Ticks past the longest delay, taking each tick's completions, so everything in flight
/// arrives. Returns how many came back.
pub fn drainSim(sim: *Sim, completions: []cc.io.Completion) u32 {
    assert(!armed);
    assert(sim.in_flight <= completions.len);
    var count: u32 = 0;
    var ticks: u32 = 0;
    while (ticks <= cc.constants.sim_completion_delay_ticks_max) : (ticks += 1) {
        sim.tick();
        if (count < completions.len) count += sim.poll(completions[count..]);
    }
    assert(count <= completions.len);
    return count;
}

const connection_state = cc.live.connection_state;

/// The state and event a state-machine call names.
const StatePair = struct {
    from: connection_state.State,
    event: connection_state.Event,
};

fn statePair(call: trip.StateCall) StatePair {
    const pair: StatePair = switch (call) {
        .free_received => .{ .from = .free, .event = .{ .received = .head_short } },
        .closing_accepted => .{ .from = .closing, .event = .accepted },
        .writing_received => .{ .from = .writing, .event = .{ .received = .{ .complete = .keep_open } } },
        .reading_body_invalid => .{ .from = .reading_body, .event = .{ .received = .{ .invalid = .bad_request } } },
        .idle_head_short => .{ .from = .idle, .event = .{ .received = .head_short } },
        .closing_drained => .{ .from = .closing, .event = .drained },
    };
    // The two pairs that break the free-entry rule are the two the cases file says also
    // trip on `transition`'s assertion without its panic; the others break no such rule.
    const breaks_free_rule = (pair.from == .free) != (pair.event == .accepted);
    assert(breaks_free_rule == (call == .free_received or call == .closing_accepted));
    // A refusal carries an error status, as the loop gives it, so `step`'s own check of the
    // event passes and only the pair is wrong.
    assert(pair.event != .received or pair.event.received != .invalid or
        @backingInt(pair.event.received.invalid) >= 400);
    return pair;
}

/// The transition a control's pair must give, or null for a pair the machine doesn't list,
/// written out from connection_state.zig's header table, not read back from `step`.
fn stateExpected(call: trip.StateCall) ?connection_state.Transition {
    const expected: ?connection_state.Transition = switch (call) {
        .idle_head_short => .{ .to = .reading_head, .action = .receive, .deadline = .read },
        .closing_drained => .{ .to = .free, .action = .release, .deadline = .clear },
        .free_received, .closing_accepted, .writing_received, .reading_body_invalid => null,
    };
    // Only drained ends on free, and only a transition to free clears the deadline.
    const pair = statePair(call);
    assert(expected == null or ((expected.?.to == .free) == (pair.event == .drained)));
    assert(expected == null or ((expected.?.to == .free) == (expected.?.deadline == .clear)));
    return expected;
}

/// Whether the machine lists the call's pair: the controls. The cases file says the same
/// through each case's outcome, and the comptime block at the top checks the two agree.
fn stateCallAllowed(call: trip.StateCall) bool {
    const allowed = stateExpected(call) != null;
    // A trip's pair is one the machine doesn't list, and a control's one it does, so a trip
    // can only stop on the machine's panic for an unlisted pair.
    const pair = statePair(call);
    assert(allowed == (connection_state.step(pair.from, pair.event) != null));
    // A control lands where the machine says: its expected transition is the listed one.
    assert(!allowed or connection_state.step(pair.from, pair.event).?.to == stateExpected(call).?.to);
    return allowed;
}

/// Ends startup (the machine allocates nothing and keeps no state), then asks `transition`
/// for the case's one pair.
fn runStateCase(startup: *cc.StartupAllocator, call: trip.StateCall, case: trip.Case) noreturn {
    assert(startup.bytes_live == 0);
    assert(startup.phase == .startup);
    startup.finishStartup();
    const pair = statePair(call);
    // Matched up to the space after the event's name, so a longer event name can't pass.
    const head = std.fmt.bufPrint(&unlisted_expected, "{s}{t}: event {t} ", .{
        trip.message_unlisted_head, pair.from, std.meta.activeTag(pair.event),
    }) catch setupFailed(case, "found the panic message buffer too short");
    assert(head.len > trip.message_unlisted_head.len);
    assert(std.mem.startsWith(u8, head, trip.message_unlisted_head));
    unlisted_expected_len = @intCast(head.len);

    child_calls_armed = child_calls;
    armed = true;
    const result = connection_state.transition(pair.from, pair.event);
    armed = false;

    if (case.trips) {
        std.debug.print("startup_trip: {s} returned without tripping: the check is missing\n", .{case.name});
        std.process.exit(exit_not_tripped);
    }
    const expected = stateExpected(call).?;
    if (!std.meta.eql(result, expected)) {
        std.debug.print("startup_trip: {s} control failed: to={t} action={t} deadline={t}\n", .{
            case.name, result.to, std.meta.activeTag(result.action), result.deadline,
        });
        std.process.exit(exit_control_failed);
    }
    std.process.exit(trip.exit_finished);
}
