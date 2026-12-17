//! The epoll I/O type, for Linux: the same contract as the io_uring type (`real.zig`), over
//! epoll and non-blocking socket calls, for hosts where io_uring is switched off (the
//! `kernel.io_uring_disabled` sysctl) or a container's seccomp profile blocks it.
//!
//! Job: let the server and the simulator run unchanged where no ring can be set up. `submit`
//! only queues an operation; `poll` does the work: it takes the readiness epoll has seen,
//! tries each operation due with one non-blocking system call (`accept4`, `recvfrom` with
//! `MSG_DONTWAIT`, `sendto` with `MSG_DONTWAIT | MSG_NOSIGNAL`), and hands back the finished
//! ones as completions. Neither ever waits.
//!
//! Readiness is edge-triggered (`EPOLLET`). Each connection's socket is registered once,
//! for reading and writing, the first time an operation on it has to wait, and an operation
//! is always tried once before it waits. An edge then means only "something changed", so a
//! connection that stays writable or has unread bytes reports nothing more, where
//! level-triggered readiness would report every idle writable socket on every poll and fill
//! the event batch with connections that have nothing to do. Edges can't be lost: an
//! operation submitted after an edge is tried at once, and registering a socket that is
//! already ready queues an edge for it.
//!
//! Operations in flight: `constants.io_operations_in_flight_max` slots, as on the ring, with
//! the same shares (`io.SlotShare`), the same wait after an accept's Backpressure
//! (`io.AcceptWait`), the same peer check (`io.PeerCheck`, SO_PEERCRED) and the same table
//! calls, so every refusal and every stop is the io_uring type's. A slot moves from `retry`
//! (to be tried at the next poll) to `waiting` (parked on its connection, or on the
//! listener, until an edge) and back, and ends `done`, queued for the caller in the order
//! it finished. Every errno is mapped by the io_uring type's own handlers, which keep the
//! same counters under the same names here.
//!
//! A short send completes short, as on the ring. A cancel completes every send and receive
//! waiting on its connection with `error.Canceled`, and reports how many it reached; one
//! not yet tried finds its entry canceled and completes the same way. A drop shuts the
//! socket down both ways, as on the ring, and tries the connection's waiting operations
//! again, so a stuck send fails with `PeerDown` and a receive reads end of stream. The
//! listener is switched to non-blocking at its first accept, since a connection can vanish
//! between an edge and the accept that would take it.
//!
//! Inputs: the connection table, submissions, listening sockets, buffers to fill.
//! Outputs: completions, time readings and random bytes.
//! Limits: as the io_uring type; one `epoll_wait` takes at most
//! `constants.io_operations_in_flight_max` events. The type itself fits the memory table's
//! row for the ring (`constants.io_ring_size_max`), which only one of the two types uses.
//!
//! Linux only: each method refuses to compile for another operating system.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("../constants.zig");
const connections = @import("../live/connections.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;
const io = @import("root.zig");
const real = @import("real.zig");
const connects = @import("connects.zig");

/// Operations in flight.
const slots_count: u32 = constants.io_operations_in_flight_max;

/// Connection table indices: a `PeerId`'s low 16 bits name one below this.
const indices_count: u32 = constants.connection_table_size_max;

/// The end of a slot list, and no slot.
const none: u32 = std.math.maxInt(u32);

/// The epoll data of a listening socket; a connection's is its `PeerId`, whose index bits
/// are below `indices_count`, so the two can't meet.
const listener_data: u64 = std.math.maxInt(u64);

/// The low 16 bits of a connecting socket's epoll data; the high bits hold its record in
/// `Epoll.connects`. Past every table's index and apart from the listener's.
const connect_tag: u64 = 0xfffe;

/// No connection registered at an index: its index bits are past every table.
const unregistered: io.PeerId = std.math.maxInt(io.PeerId);

const peer_index_mask: io.PeerId = std.math.maxInt(u16);

/// The O_NONBLOCK file status flag, as fcntl's F_GETFL returns it; its bit differs between
/// architectures, so it is read from the open flags, not the socket flags.
const o_nonblock: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));

/// What a connection's socket is registered for: both directions, and the far end closing,
/// edge-triggered.
const connection_events: u32 = linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.RDHUP | linux.EPOLL.ET;

/// What a listener is registered for.
const listener_events: u32 = linux.EPOLL.IN | linux.EPOLL.ET;

comptime {
    assert(indices_count - 1 <= peer_index_mask);
    assert((unregistered & peer_index_mask) >= indices_count);
    assert((listener_data & peer_index_mask) >= indices_count);
    assert(connect_tag >= indices_count and connect_tag != (listener_data & peer_index_mask));
    assert(connect_tag != (unregistered & peer_index_mask));
    // Slot indices and list ends fit a u32 without meeting `none`.
    assert(slots_count < none);
    // Only one of the two real I/O types runs, so the ring's row covers this one.
    assert(@sizeOf(Epoll) <= constants.io_ring_size_max);
}

const State = enum(u8) { free, retry, waiting, done };

/// One operation in flight.
const Slot = struct {
    id: io.OperationId,
    operation: io.Operation,
    /// The socket read from the table at submit, or the listener; the table refuses to
    /// release the entry while the operation is in flight, so it stays this connection's.
    socket: io.Socket,
    /// The next slot on the same waiting list, or `none`.
    next: u32,
    state: State,
    /// Meaningful once `state` is `done`.
    result: io.Result,
};

/// A queue of slot indices, first in first out, holding each slot at most once.
const Fifo = struct {
    items: [slots_count]u32,
    head: u32,
    count: u32,

    fn push(self: *Fifo, index: u32) void {
        assert(index < slots_count);
        assert(self.count < slots_count);
        self.items[(self.head + self.count) % slots_count] = index;
        self.count += 1;
    }

    fn pop(self: *Fifo) u32 {
        assert(self.count > 0);
        assert(self.head < slots_count);
        const index = self.items[self.head];
        self.head = (self.head + 1) % slots_count;
        self.count -= 1;
        return index;
    }
};

/// Setting up failed: the process or the system is out of descriptors or memory.
pub const InitError = error{EpollResources};

pub const Epoll = struct {
    epoll: io.Socket,
    /// The clock reading taken at startup. Every later reading is at or after it.
    epoch: io.Instant,
    /// The latest clock reading; the next is at or after it.
    last: io.Instant,
    /// Random bytes handed out so far, for tests and metrics.
    random_bytes: u64,
    /// Maps a peer to its socket, and takes an entry for each accepted connection. Owned by
    /// the caller; outlives this.
    table: *connections.Table,
    slots: [slots_count]Slot,
    /// Free slot indices, a stack: `free_slots[0..free_count]` are not in use.
    free_slots: [slots_count]u32,
    free_count: u32,
    /// Slots to try at the next poll.
    retry: Fifo,
    /// Slots finished, in the order they finished, to hand back.
    done: Fifo,
    /// The first slot waiting on each table index, linked through `Slot.next`.
    waiting: [indices_count]u32,
    /// The first accept waiting on a listener.
    accepts_waiting: u32,
    /// The connection whose socket is registered at each table index, or `unregistered`.
    registered: [indices_count]io.PeerId,
    events: [slots_count]linux.epoll_event,
    share: io.SlotShare,
    submitted: u64,
    completed: u64,
    /// Shutdowns `drop` has called, failed or not. For metrics.
    dropped: u64,
    /// Connections accepted and closed at once because the table was full. For metrics.
    refused: u64,
    /// Registrations refused for want of kernel memory or watches; each failed its
    /// operation with Backpressure (or, for an accept, waited as after one). For metrics.
    registrations_failed: u64,
    peer_check: io.PeerCheck,
    peer_log_at: ?io.Instant,
    peer_log_refused: u64,
    accept_wait: io.AcceptWait,
    /// Connects in flight: their sockets, addresses and deadlines, as on the ring.
    connects: connects.Connects,
    released: u64,
    // The io_uring type's errno counters, under its names, for its shared handlers.
    peer_errno_undocumented_count: u64,
    peer_errno_undocumented_last: linux.E,
    send_errno_undocumented_count: u64,
    send_errno_undocumented_last: linux.E,
    accept_errno_undocumented_count: u64,
    accept_errno_undocumented_last: linux.E,
    drop_errno_undocumented_count: u64,
    drop_errno_undocumented_last: linux.E,
    receive_errno_undocumented_count: u64,
    receive_errno_undocumented_last: linux.E,
    close_errno_undocumented_count: u64,
    close_errno_undocumented_last: linux.E,

    /// Sets up the epoll instance, in place: the type is large, so it lives where the caller
    /// keeps it (static memory in the server). `startup` proves the call happens during
    /// startup. `proxy_user` is the only user whose connections are accepted.
    pub fn init(self: *Epoll, startup: *const StartupAllocator, table: *connections.Table, proxy_user: u32) InitError!void {
        comptime assertLinux();
        assert(startup.allocationAllowed());
        assert(table.capacity() > 0 and table.capacity() <= indices_count);
        assert(proxy_user != io.user_unknown);
        const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        const err = linux.errno(rc);
        switch (err) {
            .SUCCESS => {},
            .MFILE, .NFILE, .NOMEM => return error.EpollResources,
            else => std.debug.panic("epoll_create1: errno {d}", .{@backingInt(err)}),
        }
        self.* = .{
            .epoll = @intCast(rc),
            .epoch = real.monotonicNow(),
            .last = 0,
            .random_bytes = 0,
            .table = table,
            .slots = undefined,
            .free_slots = undefined,
            .free_count = slots_count,
            .retry = .{ .items = undefined, .head = 0, .count = 0 },
            .done = .{ .items = undefined, .head = 0, .count = 0 },
            .waiting = @splat(none),
            .accepts_waiting = none,
            .registered = @splat(unregistered),
            .events = undefined,
            .share = .{},
            .submitted = 0,
            .completed = 0,
            .dropped = 0,
            .refused = 0,
            .registrations_failed = 0,
            .peer_check = .{ .proxy_user = proxy_user },
            .peer_log_at = null,
            .peer_log_refused = 0,
            .accept_wait = .{},
            .connects = .empty,
            .released = 0,
            .peer_errno_undocumented_count = 0,
            .peer_errno_undocumented_last = .SUCCESS,
            .send_errno_undocumented_count = 0,
            .send_errno_undocumented_last = .SUCCESS,
            .accept_errno_undocumented_count = 0,
            .accept_errno_undocumented_last = .SUCCESS,
            .drop_errno_undocumented_count = 0,
            .drop_errno_undocumented_last = .SUCCESS,
            .receive_errno_undocumented_count = 0,
            .receive_errno_undocumented_last = .SUCCESS,
            .close_errno_undocumented_count = 0,
            .close_errno_undocumented_last = .SUCCESS,
        };
        self.initSlots();
        self.last = self.epoch;
        assert(self.epoll >= 0);
    }

    fn initSlots(self: *Epoll) void {
        assert(self.free_count == slots_count);
        var position: u32 = 0;
        while (position < slots_count) : (position += 1) {
            self.slots[position] = .{
                .id = 0,
                .operation = .{ .cancel = .{ .peer = 0 } },
                .socket = -1,
                .next = none,
                .state = .free,
                .result = .{ .cancel = 0 },
            };
            // Pushed in reverse, so the first submission takes slot 0.
            self.free_slots[position] = slots_count - 1 - position;
        }
        assert(position == slots_count);
    }

    /// Closes the epoll instance. Call it during shutdown only, once every operation has
    /// completed.
    pub fn deinit(self: *Epoll) void {
        comptime assertLinux();
        assert(self.epoll >= 0);
        assert(self.inFlight() == 0);
        assert(self.completed == self.submitted);
        assert(self.connects.in_use == 0); // Every connect has completed.
        self.closeResult(linux.errno(linux.close(self.epoll)));
        self.* = undefined;
    }

    /// Operations submitted and not yet handed back by `poll`.
    pub fn inFlight(self: *const Epoll) u32 {
        assert(self.free_count <= slots_count);
        const result = slots_count - self.free_count;
        assert(self.retry.count + self.done.count <= result);
        return result;
    }

    /// Nanoseconds on `CLOCK_MONOTONIC`, never before the previous reading.
    pub fn now(self: *Epoll) io.Instant {
        comptime assertLinux();
        assert(self.last >= self.epoch and self.epoch > 0);
        const reading = real.monotonicNow();
        assert(reading >= self.last);
        self.last = reading;
        return reading;
    }

    /// Queues one operation, to be tried at the next `poll`. Refuses and stops exactly as
    /// the io_uring type's `submit` does, in the same order; a refusal changes nothing but,
    /// for an accept during the wait, the wait's refusal count and the clock's latest
    /// reading.
    pub fn submit(self: *Epoll, submission: io.Submission) io.SubmitError!void {
        comptime assertLinux();
        const in_flight_before = self.inFlight();
        const known = self.socketFor(submission.operation);
        self.assertIdNotInFlight(submission.id);
        self.share.assertDescriptorRoom(submission.operation);
        if (self.free_count == 0) return error.QueueFull;
        try self.share.admit(submission.operation, self.free_count);
        if (submission.operation == .accept and self.accept_wait.resume_at != null) {
            try self.accept_wait.admit(self.now());
        }
        const index = self.free_slots[self.free_count - 1];
        assert(self.slots[index].state == .free);
        // A connect's socket is opened now, past every refusal, so none is leaked; one that
        // couldn't be opened stays -1, and its first try completes it.
        const socket = known orelse self.connects.records[
            self.connects.open(index, submission.operation.connect, self.now())
        ].socket;
        self.free_count -= 1;
        self.slots[index] = .{
            .id = submission.id,
            .operation = submission.operation,
            .socket = socket,
            .next = none,
            .state = .retry,
            .result = .{ .cancel = 0 },
        };
        self.retry.push(index);
        self.submitted += 1;
        self.share.taken(submission.operation);
        self.table.operationSubmitted(submission.operation);
        assert(self.inFlight() == in_flight_before + 1);
        assert(self.completed + self.inFlight() == self.submitted);
    }

    /// Takes what epoll has seen, tries every operation due, and moves finished ones into
    /// `completions`, returning how many. Never waits: with nothing finished it returns 0.
    pub fn poll(self: *Epoll, completions: []io.Completion) u32 {
        comptime assertLinux();
        assert(completions.len > 0);
        assert(completions.len <= slots_count);
        const in_flight_before = self.inFlight();
        if (in_flight_before == 0) return 0;
        self.takeEvents();
        if (self.connects.in_use > 0) self.expireConnects();
        // Each slot is tried at most once a poll: one that must wait is parked, never put
        // back on the queue being drained.
        // A cancel takes its connection's operations off the queue, so the queue may run out
        // before `due` does.
        var due = self.retry.count;
        while (due > 0 and self.retry.count > 0) : (due -= 1) self.attempt(self.retry.pop());
        var count: u32 = 0;
        while (count < completions.len and self.done.count > 0) : (count += 1) {
            completions[count] = self.handBack(self.done.pop());
        }
        assert(self.inFlight() == in_flight_before - count);
        assert(self.completed + self.inFlight() == self.submitted);
        return count;
    }

    /// Fills `buffer` from the kernel's CSPRNG, or returns `error.RandomUnavailable` with
    /// `buffer` zeroed.
    pub fn randomBytes(self: *Epoll, buffer: []u8) io.RandomError!void {
        comptime assertLinux();
        assert(buffer.len > 0 and buffer.len <= constants.io_random_bytes_max);
        const before = self.random_bytes;
        var kernel: real.Kernel = .{};
        try real.fill(real.Kernel, &kernel, buffer);
        self.random_bytes += buffer.len;
        assert(self.random_bytes == before + buffer.len);
    }

    /// Shuts `peer`'s connection down both ways, as the io_uring type's `drop` does, then
    /// tries its waiting operations again at the next poll, so a stuck send fails with
    /// `PeerDown` and a waiting receive reads end of stream.
    pub fn drop(self: *Epoll, peer: io.PeerId) io.DropError!void {
        comptime assertLinux();
        assert(self.epoll >= 0); // Not after deinit.
        assert(self.table.lookup(peer) != null); // A live connection only.
        var kernel: real.ShutdownKernel = .{};
        return self.dropThrough(real.ShutdownKernel, &kernel, peer);
    }

    /// `drop` with shutdown(2) taken from `shutdown`, so tests can inject errnos.
    fn dropThrough(self: *Epoll, comptime Shutdown: type, shutdown: *Shutdown, peer: io.PeerId) io.DropError!void {
        assert(self.epoll >= 0); // Not after deinit.
        assert(self.table.lookup(peer) != null); // A live connection only.
        const dropped_before = self.dropped;
        try self.table.dropAdmit(peer);
        const failed = self.shutdownResult(shutdown.shutdown(self.table.get(peer).socket));
        self.dropped += 1;
        assert(self.dropped == dropped_before + 1);
        if (failed) return self.table.dropFailed(peer);
        self.wake(peer);
    }

    /// Frees `peer`'s entry and closes its socket once nothing is in flight on it, as the
    /// io_uring type's `release` does; closing the socket also takes it out of epoll.
    pub fn release(self: *Epoll, peer: io.PeerId) io.ReleaseError!void {
        comptime assertLinux();
        assert(self.epoll >= 0); // Not after deinit.
        assert(self.table.lookup(peer) != null); // A live connection only.
        const count_before = self.table.count();
        const socket = try self.table.release(peer);
        assert(socket >= 0 and socket != self.epoll);
        // The table refused while anything was counted, so nothing waits on the index.
        assert(self.waiting[peerIndex(peer)] == none);
        // A later connection at this index registers its socket afresh, even when its id
        // comes round again once the entry's generation wraps.
        self.registered[peerIndex(peer)] = unregistered;
        self.closeResult(linux.errno(linux.close(socket)));
        self.released += 1;
        assert(self.table.count() == count_before - 1);
        assert(self.table.lookup(peer) == null);
    }

    /// The socket an operation acts on, checked as the io_uring type checks it; null for a
    /// connect, whose socket `submit` opens.
    fn socketFor(self: *const Epoll, operation: io.Operation) ?io.Socket {
        if (operation == .execute) std.debug.panic("io.epoll: execute is a simulator placeholder; " ++
            "the real types have no database traffic until Postgres is framed over sockets", .{});
        real.assertOperationBytes(operation);
        assert(self.epoll >= 0);
        if (operation == .connect) return null;
        const socket: io.Socket = if (io.operationPeer(operation)) |peer| peer: {
            self.table.assertRoomFor(peer, operation);
            break :peer self.table.get(peer).socket;
        } else operation.accept.listener;
        assert(socket >= 0);
        assert(socket != self.epoll);
        return socket;
    }

    /// Stops the process when `id` is in flight already; checks the counts agree.
    fn assertIdNotInFlight(self: *const Epoll, id: io.OperationId) void {
        var occupied: u32 = 0;
        var accepts: u32 = 0;
        var cancels: u32 = 0;
        var index: u32 = 0;
        while (index < slots_count) : (index += 1) {
            const slot = &self.slots[index];
            if (slot.state == .free) continue;
            occupied += 1;
            if (slot.operation == .accept) accepts += 1;
            if (slot.operation == .cancel) cancels += 1;
            assert(slot.id != id); // An id already in flight.
        }
        assert(occupied == self.inFlight());
        assert(occupied - accepts - cancels == self.share.others_in_flight);
        assert(accepts == self.share.accepts_in_flight);
        assert(cancels == self.share.cancels_in_flight);
    }

    /// Takes one batch of edges without waiting and queues every operation waiting on them.
    fn takeEvents(self: *Epoll) void {
        assert(self.epoll >= 0);
        const rc = linux.epoll_wait(self.epoll, &self.events, slots_count, 0);
        const err = linux.errno(rc);
        switch (err) {
            .SUCCESS => {},
            // A signal: the edges stay queued for the next poll.
            .INTR => return,
            else => std.debug.panic("epoll_wait: errno {d}", .{@backingInt(err)}),
        }
        assert(rc <= slots_count);
        const count: u32 = @intCast(rc);
        for (self.events[0..count]) |event| {
            if (event.data.u64 == listener_data) {
                self.wakeAccepts();
            } else if ((event.data.u64 & peer_index_mask) == connect_tag) {
                self.wakeConnect(event.data.u64 >> 16);
            } else {
                self.wake(event.data.u64);
            }
        }
    }

    /// Queues every operation waiting on `peer` to be tried again. Another connection that
    /// held the same index before, whose edges may still arrive, wakes nothing.
    fn wake(self: *Epoll, peer: io.PeerId) void {
        const index = peerIndex(peer);
        assert(index < indices_count);
        var kept: u32 = none;
        var cursor = self.waiting[index];
        var steps: u32 = 0;
        while (cursor != none) : (steps += 1) {
            assert(steps < slots_count);
            const slot = &self.slots[cursor];
            const next = slot.next;
            assert(slot.state == .waiting);
            if (io.operationPeer(slot.operation).? == peer) {
                slot.state = .retry;
                slot.next = none;
                self.retry.push(cursor);
            } else {
                slot.next = kept;
                kept = cursor;
            }
            cursor = next;
        }
        self.waiting[index] = kept;
    }

    /// Queues every accept waiting on a listener to be tried again.
    fn wakeAccepts(self: *Epoll) void {
        var cursor = self.accepts_waiting;
        var steps: u32 = 0;
        while (cursor != none) : (steps += 1) {
            assert(steps < constants.accepts_in_flight_max);
            const slot = &self.slots[cursor];
            assert(slot.state == .waiting and slot.operation == .accept);
            const next = slot.next;
            slot.state = .retry;
            slot.next = none;
            self.retry.push(cursor);
            cursor = next;
        }
        self.accepts_waiting = none;
        assert(self.retry.count <= slots_count);
    }

    /// Queues a connect parked on its socket to be tried again. A socket that connected and
    /// whose registration couldn't be moved to its peer may still send edges under an old
    /// record; one that names no parked connect wakes nothing, and one that wakes another
    /// connect only has it ask the kernel again.
    fn wakeConnect(self: *Epoll, record: u64) void {
        assert(self.connects.in_use <= connects.records_max);
        if (record >= connects.records_max) return;
        const kept = &self.connects.records[@intCast(record)];
        if (!kept.in_use) return;
        const slot = &self.slots[kept.slot];
        assert(slot.operation == .connect);
        if (slot.state != .waiting) return;
        // Only a connect parked on its socket waits, and it registered that socket first.
        assert(kept.registered and !kept.expired);
        slot.state = .retry;
        self.retry.push(kept.slot);
    }

    /// Queues every connect whose deadline has passed to be tried, so its next try ends it
    /// with `error.TimedOut`; one queued already ends so when its turn comes.
    fn expireConnects(self: *Epoll) void {
        assert(self.connects.in_use > 0);
        assert(self.share.connects_in_flight == self.connects.in_use);
        var expired: [connects.records_max]u32 = undefined;
        const count = self.connects.expire(self.now(), &expired);
        for (expired[0..count]) |record| {
            const slot = &self.slots[self.connects.records[record].slot];
            assert(slot.operation == .connect and slot.next == none);
            if (slot.state != .waiting) continue;
            slot.state = .retry;
            self.retry.push(self.connects.records[record].slot);
        }
    }

    /// The record of the connect in slot `index`: at most `connects.records_max` to scan.
    fn recordOf(self: *const Epoll, index: u32) u32 {
        assert(self.slots[index].operation == .connect);
        assert(self.connects.in_use > 0);
        var record: u32 = 0;
        while (record < connects.records_max) : (record += 1) {
            const kept = &self.connects.records[record];
            if (kept.in_use and kept.slot == index) return record;
        }
        unreachable; // `submit` opened a record for every connect in flight.
    }

    /// Tries a connect: asks the kernel whether it has connected, parks it on its socket
    /// while it hasn't, and ends it once it has, has failed or is past its deadline.
    fn attemptConnect(self: *Epoll, index: u32) void {
        const record = self.recordOf(index);
        const kept = &self.connects.records[record];
        assert(kept.socket == self.slots[index].socket);
        assert(self.slots[index].state == .retry);
        if (kept.early) |err| {
            self.connects.close(record);
            return self.finish(index, .{ .connect = err });
        }
        var err: linux.E = .SUCCESS;
        if (!kept.expired) {
            // A second connect(2) on a socket still connecting says EALREADY, on one that
            // connected EISCONN, and on one that failed, the failure.
            err = linux.errno(linux.connect(kept.socket, @ptrCast(&kept.address), kept.address_len));
            if (err == .INPROGRESS or err == .ALREADY) return self.parkConnect(index, record);
            if (err == .ISCONN) err = .SUCCESS;
        }
        const ended = kept.*;
        self.connects.close(record);
        const result = self.connectTake(ended, err);
        // Edges on the connected socket now belong to its peer, as `park` would register it.
        if (result) |peer| {
            if (self.register(ended.socket, peer, connection_events)) self.registered[peerIndex(peer)] = peer;
        } else |_| {}
        self.finish(index, .{ .connect = result });
    }

    /// Parks a connect on its socket until an edge, registering the socket first if it
    /// hasn't been; a refused registration ends it with Backpressure.
    fn parkConnect(self: *Epoll, index: u32, record: u32) void {
        const kept = &self.connects.records[record];
        assert(self.slots[index].state == .retry);
        assert(kept.in_use and kept.slot == index and !kept.expired);
        if (!kept.registered) {
            const data = (@as(u64, record) << 16) | connect_tag;
            if (!self.register(kept.socket, data, connection_events)) {
                const ended = kept.*;
                self.connects.close(record);
                self.closeResult(linux.errno(linux.close(ended.socket)));
                return self.finish(index, .{ .connect = error.Backpressure });
            }
            kept.registered = true;
        }
        self.slots[index].state = .waiting;
    }

    /// Tries one operation with one non-blocking call.
    fn attempt(self: *Epoll, index: u32) void {
        const slot = &self.slots[index];
        assert(slot.state == .retry);
        assert(slot.next == none);
        switch (slot.operation) {
            .send => |send| self.attemptSend(index, send),
            .receive => |receive| self.attemptReceive(index, receive),
            .accept => self.attemptAccept(index),
            .connect => self.attemptConnect(index),
            .cancel => |cancel| self.finish(index, .{ .cancel = self.cancelWaiting(cancel.peer) }),
            .execute => unreachable, // `socketFor` stopped the process.
        }
    }

    fn attemptSend(self: *Epoll, index: u32, send: io.Send) void {
        assert(send.bytes.len > 0);
        assert(self.slots[index].operation == .send);
        const flags = linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL;
        const rc = linux.sendto(self.slots[index].socket, send.bytes.ptr, send.bytes.len, flags, null, 0);
        const err = linux.errno(rc);
        if (err == .AGAIN) return self.park(index, send.peer);
        const sent = self.sendResult(kernelResult(rc, err), @intCast(send.bytes.len));
        self.finish(index, .{ .send = sent });
    }

    fn attemptReceive(self: *Epoll, index: u32, receive: io.Receive) void {
        assert(receive.buffer.len > 0);
        assert(self.slots[index].operation == .receive);
        const buffer = receive.buffer;
        const rc = linux.recvfrom(self.slots[index].socket, buffer.ptr, buffer.len, linux.MSG.DONTWAIT, null, null);
        const err = linux.errno(rc);
        if (err == .AGAIN) return self.park(index, receive.peer);
        const received = self.receiveResult(kernelResult(rc, err), @intCast(buffer.len));
        self.finish(index, .{ .receive = received });
    }

    /// Completes every send and receive on `peer` that hasn't finished, waiting or queued
    /// to be tried, with `error.Canceled`, and returns how many it reached.
    fn cancelWaiting(self: *Epoll, peer: io.PeerId) u32 {
        assert(self.table.get(peer).canceled);
        const index = peerIndex(peer);
        var kept: u32 = none;
        var reached: u32 = self.cancelQueued(peer);
        var cursor = self.waiting[index];
        var steps: u32 = 0;
        while (cursor != none) : (steps += 1) {
            assert(steps < slots_count);
            const slot = &self.slots[cursor];
            const next = slot.next;
            slot.next = none;
            if (io.operationPeer(slot.operation).? != peer) {
                slot.next = kept;
                kept = cursor;
            } else {
                slot.state = .retry; // `finish` takes a slot being tried.
                reached += 1;
                const result: io.Result = switch (slot.operation) {
                    .send => .{ .send = error.Canceled },
                    .receive => .{ .receive = error.Canceled },
                    .accept, .cancel, .execute, .connect => unreachable, // Never parked on a peer.
                };
                self.finish(cursor, result);
            }
            cursor = next;
        }
        self.waiting[index] = kept;
        assert(reached < slots_count); // The cancel holds a slot itself.
        return reached;
    }

    /// Takes the sends and receives on `peer` off the queue to be tried, completing each
    /// with `error.Canceled`, and returns how many; the rest keep their order.
    fn cancelQueued(self: *Epoll, peer: io.PeerId) u32 {
        const queued = self.retry.count;
        assert(queued < slots_count); // The cancel being tried was popped.
        var reached: u32 = 0;
        var position: u32 = 0;
        while (position < queued) : (position += 1) {
            const index = self.retry.pop();
            const operation = self.slots[index].operation;
            const named = io.operationPeer(operation);
            if (named == null or named.? != peer or operation == .cancel) {
                self.retry.push(index);
                continue;
            }
            reached += 1;
            const result: io.Result = switch (operation) {
                .send => .{ .send = error.Canceled },
                .receive => .{ .receive = error.Canceled },
                .accept, .cancel, .execute, .connect => unreachable, // Kept above.
            };
            self.finish(index, result);
        }
        assert(self.retry.count + reached == queued);
        return reached;
    }

    fn attemptAccept(self: *Epoll, index: u32) void {
        const listener = self.slots[index].socket;
        assert(listener >= 0);
        assert(self.slots[index].operation == .accept);
        self.makeNonblocking(listener);
        const flags = linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK;
        const rc = linux.accept4(listener, null, null, flags);
        const err = linux.errno(rc);
        if (err == .AGAIN) {
            if (self.register(listener, listener_data, listener_events)) {
                self.slots[index].state = .waiting;
                self.slots[index].next = self.accepts_waiting;
                self.accepts_waiting = index;
                return;
            }
            return self.finish(index, .{ .accept = self.acceptBackpressure() });
        }
        if (err != .SUCCESS) {
            const failed = self.acceptFailed(err);
            if (failed == error.Backpressure) self.accept_wait.begin(self.now());
            return self.finish(index, .{ .accept = failed });
        }
        self.finish(index, .{ .accept = self.acceptTake(@intCast(rc)) });
    }

    /// Backpressure for an accept that couldn't wait: the wait starts as after any other.
    fn acceptBackpressure(self: *Epoll) io.AcceptError {
        assert(self.registrations_failed > 0);
        assert(self.epoll >= 0);
        self.accept_wait.begin(self.now());
        return error.Backpressure;
    }

    /// Checks who connected on the new `socket`, then takes a table entry for it; a stranger
    /// or a full table closes it at once, as on the ring.
    fn acceptTake(self: *Epoll, socket: io.Socket) io.AcceptError!io.PeerId {
        assert(socket >= 0 and socket != self.epoll);
        const count_before = self.table.count();
        try self.admitPeer(socket);
        const peer = self.table.acquire(socket) catch |err| switch (err) {
            error.TableFull => {
                // Accepts hold all theirs, or every entry is in use.
                assert(self.table.accepted == self.table.capacity() - self.table.reserved or count_before == self.table.capacity());
                self.closeResult(linux.errno(linux.close(socket)));
                self.refused += 1;
                return error.TableFull;
            },
        };
        assert(self.table.count() == count_before + 1);
        return peer;
    }

    /// Sets O_NONBLOCK on `listener` unless it is set already.
    fn makeNonblocking(self: *const Epoll, listener: io.Socket) void {
        assert(listener >= 0 and listener != self.epoll);
        const flags = linux.fcntl(listener, linux.F.GETFL, 0);
        const err = linux.errno(flags);
        if (err != .SUCCESS) std.debug.panic("fcntl(F_GETFL) on a listener: errno {d}", .{@backingInt(err)});
        if ((flags & o_nonblock) != 0) return;
        const set = linux.errno(linux.fcntl(listener, linux.F.SETFL, flags | o_nonblock));
        if (set != .SUCCESS) std.debug.panic("fcntl(F_SETFL) on a listener: errno {d}", .{@backingInt(set)});
        assert((linux.fcntl(listener, linux.F.GETFL, 0) & o_nonblock) != 0);
    }

    /// Parks a send or a receive on its connection until an edge, registering the socket
    /// first if this connection hasn't been; a refused registration fails it with
    /// Backpressure, so the caller tries again later.
    fn park(self: *Epoll, index: u32, peer: io.PeerId) void {
        const slot = &self.slots[index];
        assert(slot.state == .retry);
        assert(io.operationPeer(slot.operation).? == peer);
        const at = peerIndex(peer);
        if (self.registered[at] != peer) {
            if (!self.register(slot.socket, peer, connection_events)) {
                const result: io.Result = switch (slot.operation) {
                    .send => .{ .send = error.Backpressure },
                    .receive => .{ .receive = error.Backpressure },
                    .accept, .cancel, .execute, .connect => unreachable, // Only these are parked here.
                };
                return self.finish(index, result);
            }
            self.registered[at] = peer;
        }
        slot.state = .waiting;
        slot.next = self.waiting[at];
        self.waiting[at] = index;
    }

    /// Registers `socket` for `events` with `data`, or updates a registration it already
    /// has (a socket handed to a new entry keeps its old one). Either queues an edge if the
    /// socket is ready now. Returns false when the kernel is out of memory or watches.
    fn register(self: *Epoll, socket: io.Socket, data: u64, events: u32) bool {
        assert(socket >= 0 and socket != self.epoll);
        assert((events & linux.EPOLL.ET) != 0);
        var event: linux.epoll_event = .{ .events = events, .data = .{ .u64 = data } };
        var err = linux.errno(linux.epoll_ctl(self.epoll, linux.EPOLL.CTL_ADD, socket, &event));
        if (err == .EXIST) err = linux.errno(linux.epoll_ctl(self.epoll, linux.EPOLL.CTL_MOD, socket, &event));
        switch (err) {
            .SUCCESS => return true,
            .NOMEM, .NOSPC => {
                self.registrations_failed += 1;
                return false;
            },
            else => std.debug.panic("epoll_ctl: errno {d}", .{@backingInt(err)}),
        }
    }

    /// Marks a slot being tried as finished with `result`, queued to hand back.
    fn finish(self: *Epoll, index: u32, result: io.Result) void {
        const slot = &self.slots[index];
        assert(slot.state == .retry);
        assert(std.meta.activeTag(result) == std.meta.activeTag(slot.operation));
        slot.state = .done;
        slot.result = result;
        self.done.push(index);
    }

    /// Frees a finished slot and builds its completion.
    fn handBack(self: *Epoll, index: u32) io.Completion {
        const slot = self.slots[index];
        assert(slot.state == .done);
        assert(slot.next == none);
        self.slots[index].state = .free;
        self.free_slots[self.free_count] = index;
        self.free_count += 1;
        self.completed += 1;
        self.share.released(slot.operation);
        if (io.operationPeer(slot.operation)) |peer| {
            const canceled = switch (slot.result) {
                .send => |sent| sent == error.Canceled,
                .receive => |received| received == error.Canceled,
                else => false,
            };
            // Only a cancel of the operation's connection ends it so.
            if (canceled) self.table.assertCanceled(peer);
            self.table.operationCompleted(slot.operation);
        }
        return .{ .id = slot.id, .result = slot.result };
    }

    // The io_uring type's result handlers, over this type's counters of the same names.
    // Public because `admitPeer`, in real.zig, calls the others through this type.
    pub const sendResult = real.Real.sendResult;
    pub const receiveResult = real.Real.receiveResult;
    pub const acceptFailed = real.Real.acceptFailed;
    pub const connectTake = real.Real.connectTake;
    pub const admitPeer = real.Real.admitPeer;
    pub const peerOf = real.Real.peerOf;
    pub const logRefusals = real.Real.logRefusals;
    pub const closeResult = real.Real.closeResult;
    pub const shutdownResult = real.Real.shutdownResult;
};

/// A peer's table index: its id's low 16 bits.
fn peerIndex(peer: io.PeerId) u32 {
    const index: u32 = @intCast(peer & peer_index_mask);
    assert(index < indices_count);
    assert(peer != unregistered);
    return index;
}

/// A non-blocking call's outcome as an io_uring completion's `res`: the count, or the
/// errno negated, so the io_uring type's handlers read it.
fn kernelResult(rc: usize, err: linux.E) i32 {
    assert(@backingInt(err) < 4096);
    if (err != .SUCCESS) return -@as(i32, @backingInt(err));
    // A send or receive moves at most one message or one buffer, far below 2 GiB.
    assert(rc <= std.math.maxInt(i32));
    return @intCast(rc);
}

fn assertLinux() void {
    comptime {
        if (builtin.target.os.tag != .linux) {
            @compileError("io.epoll.Epoll needs Linux (epoll, CLOCK_MONOTONIC, getrandom)");
        }
        assert(builtin.target.os.tag == .linux);
    }
}

const testing = std.testing;

/// Empty polls `pollUntil` allows, 1 ms apart. Reason: a socket call on a local socket
/// finishes at once; a second is ample even on a loaded CI machine.
const poll_attempts_max: u32 = 1_000;

/// Polls, 1 ms apart, a waiting operation must stay pending for. Reason: one that could go
/// on finishes at the next poll; 20 ms shows it is waiting, not slow.
const stuck_polls: u32 = 20;

/// Bytes each write of `fillSendBuffer` offers, and writes it allows. Reason: a socketpair's
/// buffer is a few hundred KiB by default; 4,096 writes of 4 KiB are 16 MiB, far past it.
const fill_chunk_bytes: u32 = 4096;
const fill_writes_max: u32 = 4096;

/// Entries the cancel tests take: one for each cancel the shares keep room for.
const cancel_entries: u32 = io.SlotShare.cancels_max;

/// The fixture's table: the peer, three spare entries, and the cancels' entries.
const fixture_table_size: u32 = 4 + cancel_entries;

/// Sets up either real type in place: the io_uring type returns itself, the epoll type
/// fills the memory given.
fn initIO(comptime IO: type, target: *IO, startup: *const StartupAllocator, table: *connections.Table) !void {
    comptime assert(IO == real.Real or IO == Epoll);
    assert(table.capacity() > 0);
    if (IO == Epoll) return target.init(startup, table, linux.geteuid());
    target.* = try real.Real.init(startup, table, linux.geteuid());
}

/// One end of a socketpair in a table, and an I/O type over it, on the heap: the epoll type
/// is too large for a test's stack.
fn Fixture(comptime IO: type) type {
    return struct {
        const Self = @This();
        startup: StartupAllocator,
        /// Taken during startup; frees the table at shutdown.
        gpa: std.mem.Allocator,
        table: connections.Table,
        io: IO,
        local: linux.fd_t,
        remote: linux.fd_t,
        peer: io.PeerId,

        fn create() !*Self {
            const self = try testing.allocator.create(Self);
            errdefer testing.allocator.destroy(self);
            var fds: [2]linux.fd_t = undefined;
            const flags = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, flags, 0, &fds)));
            self.local = fds[0];
            self.remote = fds[1];
            self.startup = .init(testing.allocator, fixture_table_size * connections.entry_bytes);
            self.gpa = self.startup.allocator();
            self.table = try connections.Table.init(self.gpa, fixture_table_size);
            self.peer = try self.table.acquire(self.local);
            try initIO(IO, &self.io, &self.startup, &self.table);
            self.startup.finishStartup();
            assert(self.table.count() == 1);
            return self;
        }

        fn destroy(self: *Self) void {
            assert(self.table.count() == 1);
            self.io.deinit();
            assert(!self.table.get(self.peer).busy());
            closeFirst(&self.table, self.peer);
            const socket = self.table.release(self.peer) catch unreachable;
            assert(socket == self.local);
            self.startup.beginShutdown();
            self.table.deinit(self.gpa);
            assert(self.startup.bytes_live == 0);
            _ = linux.close(self.local);
            if (self.remote >= 0) _ = linux.close(self.remote);
            testing.allocator.destroy(self);
        }

        fn submit(self: *Self, id: io.OperationId, operation: io.Operation) !void {
            assert(operation != .execute);
            try self.io.submit(.{ .id = id, .operation = operation });
        }

        /// Releases the peer from the table and takes the same socket again, as a new
        /// connection with a new id.
        fn renew(self: *Self) !void {
            closeFirst(&self.table, self.peer);
            try testing.expectEqual(self.local, try self.table.release(self.peer));
            const before = self.peer;
            self.peer = try self.table.acquire(self.local);
            assert(self.peer != before);
        }
    };
}

fn closeFirst(table: *connections.Table, peer: io.PeerId) void {
    assert(table.lookup(peer) != null);
    if (table.get(peer).state != .closing) table.setState(peer, .closing);
    assert(table.get(peer).state == .closing);
}

fn pause() void {
    const interval: linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
    assert(interval.nsec < std.time.ns_per_s);
    _ = linux.nanosleep(&interval, null);
}

/// Polls until `want` completions have arrived, or fails the test.
fn pollUntil(target: anytype, completions: []io.Completion, want: u32) !void {
    assert(want > 0 and want <= completions.len);
    var count: u32 = 0;
    var attempts: u32 = 0;
    while (count < want and attempts < poll_attempts_max) : (attempts += 1) {
        const got = target.poll(completions[count..want]);
        count += got;
        if (got == 0) pause();
    }
    assert(attempts <= poll_attempts_max);
    try testing.expectEqual(want, count);
}

/// Polls `stuck_polls` times, 1 ms apart, and fails the test if anything completes.
fn expectStuck(target: anytype) !void {
    const in_flight = target.inFlight();
    assert(in_flight > 0);
    var completions: [1]io.Completion = undefined;
    var polls: u32 = 0;
    while (polls < stuck_polls) : (polls += 1) {
        try testing.expectEqual(@as(u32, 0), target.poll(&completions));
        pause();
    }
    assert(polls == stuck_polls);
    try testing.expectEqual(in_flight, target.inFlight());
}

/// Writes into `socket` without waiting until its send buffer is full; returns the bytes.
fn fillSendBuffer(socket: linux.fd_t) !u64 {
    assert(socket >= 0);
    const chunk: [fill_chunk_bytes]u8 = @splat('f');
    var written: u64 = 0;
    var writes: u32 = 0;
    while (writes < fill_writes_max) : (writes += 1) {
        const rc = linux.sendto(socket, &chunk, chunk.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        const err = linux.errno(rc);
        if (err == .AGAIN) break;
        try testing.expectEqual(linux.E.SUCCESS, err);
        assert(rc > 0 and rc <= chunk.len);
        written += rc;
    }
    try testing.expect(writes < fill_writes_max and written > 0);
    return written;
}

/// Reads `remote` until end of stream, and returns the bytes read.
fn readToEnd(remote: linux.fd_t) !u64 {
    assert(remote >= 0);
    var scratch: [fill_chunk_bytes]u8 = undefined;
    var total: u64 = 0;
    var reads: u32 = 0;
    while (reads < fill_writes_max + poll_attempts_max) : (reads += 1) {
        const rc = linux.recvfrom(remote, &scratch, scratch.len, linux.MSG.DONTWAIT, null, null);
        const err = linux.errno(rc);
        if (err == .AGAIN) {
            pause();
            continue;
        }
        try testing.expectEqual(linux.E.SUCCESS, err);
        if (rc == 0) return total;
        total += rc;
    }
    assert(reads == fill_writes_max + poll_attempts_max);
    return error.TestStreamNeverEnded;
}

fn writeAll(socket: linux.fd_t, bytes: []const u8) !void {
    assert(socket >= 0);
    assert(bytes.len > 0);
    const rc = linux.sendto(socket, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try testing.expectEqual(bytes.len, rc);
}

/// The types every shared test runs on.
const both = .{ real.Real, Epoll };

test "epoll: the type meets the I/O contract" {
    io.assertContract(Epoll);
    try testing.expect(comptime io.contractError(Epoll) == null);
}

test "epoll: clock readings never go back, and random draws fill and differ" {
    const fixture = try Fixture(Epoll).create();
    defer fixture.destroy();
    var previous = fixture.io.now();
    var readings: u32 = 0;
    while (readings < 1_000) : (readings += 1) {
        const reading = fixture.io.now();
        try testing.expect(reading >= previous);
        previous = reading;
    }
    var first: [32]u8 = @splat(0);
    var second: [32]u8 = @splat(0);
    try fixture.io.randomBytes(&first);
    try fixture.io.randomBytes(&second);
    try testing.expect(!std.mem.eql(u8, &first, &second));
    try testing.expectEqual(@as(u64, 64), fixture.io.random_bytes);
}

test "both types: a send over a socketpair completes with its byte count" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        try fixture.submit(41, .{ .send = .{ .peer = fixture.peer, .bytes = "hello" } });
        try testing.expectEqual(@as(u32, 1), fixture.io.inFlight());
        var completions: [4]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(io.OperationId, 41), completions[0].id);
        try testing.expectEqual(@as(u32, 5), try completions[0].result.send);
        try testing.expectEqual(@as(u32, 0), fixture.io.inFlight());
        var received: [8]u8 = undefined;
        const rc = linux.read(fixture.remote, &received, received.len);
        try testing.expectEqualStrings("hello", received[0..rc]);
        try testing.expectEqual(@as(u32, 0), fixture.io.poll(&completions));
    }
}

test "both types: a receive waits for bytes, reads them short of its buffer, then end of stream" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var buffer: [64]u8 = @splat(0);
        const receive: io.Operation = .{ .receive = .{ .peer = fixture.peer, .buffer = &buffer } };
        try fixture.submit(51, receive);
        // Nothing written yet: the receive waits, and an edge wakes it once bytes arrive.
        try expectStuck(&fixture.io);
        try writeAll(fixture.remote, "GET / HTTP/1.1\r\n");
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(io.OperationId, 51), completions[0].id);
        const received = try completions[0].result.receive;
        try testing.expectEqualStrings("GET / HTTP/1.1\r\n", buffer[0..received]);
        try testing.expect(std.mem.allEqual(u8, buffer[received..], 0));
        try testing.expect(!fixture.table.get(fixture.peer).receiving);
        // The far end closes: the next receive reads end of stream.
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.close(fixture.remote)));
        fixture.remote = -1;
        try fixture.submit(52, receive);
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(u32, 0), try completions[0].result.receive);
        try testing.expectEqual(@as(u64, 0), fixture.io.receive_errno_undocumented_count);
    }
}

test "both types: drop fails a send stuck on a client that stopped reading, and every later one" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        const filled = try fillSendBuffer(fixture.local);
        const stuck: [fill_chunk_bytes]u8 = @splat('s');
        try fixture.submit(21, .{ .send = .{ .peer = fixture.peer, .bytes = &stuck } });
        try expectStuck(&fixture.io);
        closeFirst(&fixture.table, fixture.peer);
        try testing.expectError(error.OperationsInFlight, fixture.table.release(fixture.peer));
        try fixture.io.drop(fixture.peer);
        try fixture.io.drop(fixture.peer); // A second drop is harmless.
        try testing.expectEqual(@as(u64, 2), fixture.io.dropped);
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(io.OperationId, 21), completions[0].id);
        try testing.expectError(error.PeerDown, completions[0].result.send);
        try fixture.submit(22, .{ .send = .{ .peer = fixture.peer, .bytes = "late" } });
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectError(error.PeerDown, completions[0].result.send);
        try fixture.renew();
        // The client reads what fitted before the drop, none of the stuck send, then the end.
        try testing.expectEqual(filled, try readToEnd(fixture.remote));
    }
}

test "both types: a drop ends a waiting receive as end of stream" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var buffer: [16]u8 = undefined;
        try fixture.submit(61, .{ .receive = .{ .peer = fixture.peer, .buffer = &buffer } });
        try expectStuck(&fixture.io);
        try fixture.io.drop(fixture.peer);
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(io.OperationId, 61), completions[0].id);
        try testing.expectEqual(@as(u32, 0), try completions[0].result.receive);
        try fixture.renew();
    }
}

test "epoll: a cancel reaches a receive woken behind it, which never reads" {
    const fixture = try Fixture(Epoll).create();
    defer fixture.destroy();
    var buffer: [16]u8 = undefined;
    try fixture.submit(91, .{ .receive = .{ .peer = fixture.peer, .buffer = &buffer } });
    try expectStuck(&fixture.io);
    try fixture.submit(92, .{ .cancel = .{ .peer = fixture.peer } });
    // Bytes arrive with the cancel queued: the edge queues the receive behind it.
    try writeAll(fixture.remote, "x");
    var completions: [2]io.Completion = undefined;
    try pollUntil(&fixture.io, &completions, 2);
    for (completions) |completion| switch (completion.id) {
        91 => try testing.expectError(error.Canceled, completion.result.receive),
        92 => try testing.expectEqual(@as(u32, 1), completion.result.cancel),
        else => return error.TestUnexpectedResult,
    };
    try fixture.renew();
}

test "both types: a cancelled receive completes once, as Canceled, and a second cancel reaches none" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var buffer: [16]u8 = undefined;
        try fixture.submit(71, .{ .receive = .{ .peer = fixture.peer, .buffer = &buffer } });
        try expectStuck(&fixture.io);
        try fixture.submit(72, .{ .cancel = .{ .peer = fixture.peer } });
        var completions: [2]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 2);
        var canceled: u32 = 0;
        var reached: ?u32 = null;
        for (completions) |completion| switch (completion.id) {
            71 => canceled += @intFromBool(completion.result.receive == error.Canceled),
            72 => reached = completion.result.cancel,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(@as(u32, 1), canceled);
        try testing.expectEqual(@as(?u32, 1), reached);
        // The receive completed once: nothing more is in flight, and nothing more completed.
        try writeAll(fixture.remote, "x");
        try testing.expectEqual(@as(u32, 0), fixture.io.inFlight());
        try testing.expectEqual(fixture.io.submitted, fixture.io.completed);
        try fixture.submit(73, .{ .cancel = .{ .peer = fixture.peer } });
        try pollUntil(&fixture.io, completions[0..1], 1);
        try testing.expectEqual(@as(io.OperationId, 73), completions[0].id);
        try testing.expectEqual(@as(u32, 0), completions[0].result.cancel);
        try fixture.renew();
    }
}

test "both types: a peer that closes with bytes unread fails the send stuck on it with PeerDown" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        _ = try fillSendBuffer(fixture.local);
        const stuck: [fill_chunk_bytes]u8 = @splat('s');
        try fixture.submit(81, .{ .send = .{ .peer = fixture.peer, .bytes = &stuck } });
        try expectStuck(&fixture.io);
        // The client goes away with bytes unread, mid-send.
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.close(fixture.remote)));
        fixture.remote = -1;
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(io.OperationId, 81), completions[0].id);
        try testing.expectError(error.PeerDown, completions[0].result.send);
        try testing.expectEqual(@as(u64, 0), fixture.io.send_errno_undocumented_count);
    }
}

test "epoll: a peer that stops reading gets short sends, then a send that waits until its drop" {
    const fixture = try Fixture(Epoll).create();
    defer fixture.destroy();
    // The client reads nothing; each send goes out as far as the buffer has room.
    const large: [constants.http_response_size_max]u8 = @splat('L');
    var sent_total: u64 = 0;
    var short = false;
    var completions: [1]io.Completion = undefined;
    var round: u32 = 0;
    while (!short and round < fill_writes_max) : (round += 1) {
        try fixture.submit(round, .{ .send = .{ .peer = fixture.peer, .bytes = &large } });
        try pollUntil(&fixture.io, &completions, 1);
        const sent = try completions[0].result.send;
        try testing.expect(sent > 0 and sent <= large.len);
        sent_total += sent;
        short = sent < large.len;
    }
    try testing.expect(short);
    // The buffer is full now: the next send waits for the client, which never reads.
    try fixture.submit(fill_writes_max, .{ .send = .{ .peer = fixture.peer, .bytes = "more" } });
    try expectStuck(&fixture.io);
    // What the server does when that send's write deadline passes: drop, and it fails.
    try fixture.io.drop(fixture.peer);
    try pollUntil(&fixture.io, &completions, 1);
    try testing.expectError(error.PeerDown, completions[0].result.send);
    try fixture.renew();
    try testing.expectEqual(sent_total, try readToEnd(fixture.remote));
}

/// Bytes the paused-reader test sends: many times the smallest send buffer the kernel
/// allows, so a send can't go out whole while the reader pauses.
const paused_reader_bytes: u32 = 64 * 1024;
/// Seeds for when the paused reader reads and how much. A failed check prints its seed.
const paused_reader_seeds = [_]u64{ 1, 0x5eed, 0xdead_beef };
/// Polls one run may take. Reason: the reader reads on about one poll in four, at least a
/// byte each time and on average half a page, so a run needs a few hundred; each poll
/// pauses at most 1 ms, so this is seconds.
const paused_reader_polls_max: u32 = 20_000;

/// The byte the paused-reader test sends at `index`: not a repeat of any short period, so
/// a send resumed from the wrong offset puts the wrong byte in the stream.
fn patternByte(index: u32) u8 {
    return @truncate((index *% 31) +% (index >> 8) +% (index >> 16));
}

test "both types: a response larger than the send buffer, read with pauses, goes out in short sends, each resumed where the last stopped" {
    var pattern: [paused_reader_bytes]u8 = undefined;
    for (&pattern, 0..) |*byte, index| byte.* = patternByte(@intCast(index));
    inline for (both) |IO| {
        for (paused_reader_seeds) |seed| {
            errdefer std.debug.print("{s}: paused reader failed with seed 0x{x}\n", .{ @typeName(IO), seed });
            var prng: std.Random.DefaultPrng = .init(seed);
            const random = prng.random();
            const fixture = try Fixture(IO).create();
            defer fixture.destroy();
            // The kernel raises a size this small to its least.
            const size: c_int = 1;
            const set = linux.setsockopt(fixture.local, linux.SOL.SOCKET, linux.SO.SNDBUF, @ptrCast(&size), @sizeOf(c_int));
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(set));
            // Bytes completions report sent; bytes the reader has checked against the pattern.
            var offset: u32 = 0;
            var received: u32 = 0;
            var sends: u32 = 0;
            var shorts: u32 = 0;
            var in_flight = false;
            var completions: [1]io.Completion = undefined;
            var scratch: [fill_chunk_bytes]u8 = undefined;
            // A failed check can leave a send in flight, which the fixture refuses to close
            // over: read the far end until it completes, so the failure is reported, not an
            // assertion in teardown.
            errdefer {
                var settles: u32 = 0;
                while (fixture.io.inFlight() > 0 and settles < poll_attempts_max) : (settles += 1) {
                    _ = linux.recvfrom(fixture.remote, &scratch, scratch.len, linux.MSG.DONTWAIT, null, null);
                    _ = fixture.io.poll(&completions);
                    pause();
                }
            }
            var polls: u32 = 0;
            while (received < paused_reader_bytes or in_flight) : (polls += 1) {
                if (polls == paused_reader_polls_max) return error.TestPausedReaderStalled;
                if (!in_flight and offset < paused_reader_bytes) {
                    try fixture.submit(sends, .{ .send = .{ .peer = fixture.peer, .bytes = pattern[offset..] } });
                    sends += 1;
                    in_flight = true;
                }
                if (in_flight and fixture.io.poll(&completions) == 1) {
                    try testing.expectEqual(@as(io.OperationId, sends - 1), completions[0].id);
                    const sent = try completions[0].result.send;
                    const left = paused_reader_bytes - offset;
                    try testing.expect(sent > 0 and sent <= left);
                    if (sent < left) shorts += 1;
                    offset += sent;
                    in_flight = false;
                }
                // The reader pauses on most polls, then reads a seeded amount.
                if (random.uintLessThan(u32, 4) != 0) {
                    pause();
                    continue;
                }
                const want = random.intRangeAtMost(u32, 1, scratch.len);
                const rc = linux.recvfrom(fixture.remote, &scratch, want, linux.MSG.DONTWAIT, null, null);
                if (linux.errno(rc) == .AGAIN) continue;
                try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
                try testing.expect(rc > 0 and rc <= paused_reader_bytes - received);
                const got: u32 = @intCast(rc);
                try testing.expectEqualSlices(u8, pattern[received..][0..got], scratch[0..got]);
                received += got;
            }
            assert(polls <= paused_reader_polls_max);
            try testing.expectEqual(paused_reader_bytes, offset);
            try testing.expectEqual(paused_reader_bytes, received);
            // Every send but the last went short, and at least one did.
            try testing.expect(shorts > 0);
            try testing.expectEqual(sends, shorts + 1);
            try testing.expectEqual(@as(u32, 0), fixture.io.inFlight());
            try testing.expectEqual(@as(connections.SendCount, 0), fixture.table.get(fixture.peer).sends_in_flight);
        }
    }
}

/// A listener on an abstract Unix name, and a client socket for it.
const Loopback = struct {
    listener: linux.fd_t,
    client: linux.fd_t,
    address: linux.sockaddr.un,
    address_len: linux.socklen_t,

    fn open(self: *Loopback) !void {
        const flags = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
        self.listener = try socketOpen(flags);
        errdefer _ = linux.close(self.listener);
        self.address = .{ .path = @splat(0) };
        // Binding the family alone asks the kernel to pick an abstract name; read it back.
        const family_len: linux.socklen_t = @offsetOf(linux.sockaddr.un, "path");
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(self.listener, @ptrCast(&self.address), family_len)));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(self.listener, 4)));
        self.address_len = @sizeOf(linux.sockaddr.un);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(self.listener, @ptrCast(&self.address), &self.address_len)));
        self.client = try socketOpen(flags);
        assert(self.listener != self.client);
        assert(self.address.family == linux.AF.UNIX);
    }

    fn connect(self: *Loopback) !void {
        assert(self.client >= 0);
        assert(self.address_len > @offsetOf(linux.sockaddr.un, "path"));
        const rc = linux.connect(self.client, @ptrCast(&self.address), self.address_len);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    }

    fn close(self: *Loopback) void {
        assert(self.listener >= 0);
        assert(self.client >= 0);
        _ = linux.close(self.client);
        _ = linux.close(self.listener);
    }
};

fn socketOpen(flags: u32) !linux.fd_t {
    assert((flags & linux.SOCK.CLOEXEC) != 0);
    assert((flags & linux.SOCK.STREAM) != 0);
    const rc = linux.socket(linux.AF.UNIX, flags, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    return @intCast(rc);
}

/// Reads `client` without waiting until something other than EAGAIN comes back, and
/// checks it is end of stream.
fn expectClosedByPeer(client: linux.fd_t) !void {
    assert(client >= 0);
    var received: [1]u8 = undefined;
    var rc: usize = 0;
    var attempts: u32 = 0;
    while (attempts < poll_attempts_max) : (attempts += 1) {
        rc = linux.recvfrom(client, &received, received.len, linux.MSG.DONTWAIT, null, null);
        if (linux.errno(rc) != .AGAIN) break;
        pause();
    }
    assert(attempts <= poll_attempts_max);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try testing.expectEqual(@as(usize, 0), rc);
}

test "both types: an accept waits for a client, then takes a table entry for it" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var loopback: Loopback = undefined;
        try loopback.open();
        defer loopback.close();
        try fixture.submit(9, .{ .accept = .{ .listener = loopback.listener } });
        try expectStuck(&fixture.io);
        try loopback.connect();
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(io.OperationId, 9), completions[0].id);
        const peer = try completions[0].result.accept;
        try testing.expectEqual(@as(u32, 2), fixture.table.count());
        // The new connection carries bytes both ways through the I/O type.
        try writeAll(loopback.client, "hi");
        var buffer: [4]u8 = undefined;
        try fixture.submit(10, .{ .receive = .{ .peer = peer, .buffer = &buffer } });
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqualStrings("hi", buffer[0..try completions[0].result.receive]);
        closeFirst(&fixture.table, peer);
        try fixture.io.release(peer);
        try testing.expectEqual(@as(u64, 1), fixture.io.released);
        try expectClosedByPeer(loopback.client);
    }
}

test "both types: a connection from a user other than the proxy's is closed and refused" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        const user = linux.geteuid();
        fixture.io.peer_check = .{ .proxy_user = if (user == 0) 1 else user - 1 };
        var loopback: Loopback = undefined;
        try loopback.open();
        defer loopback.close();
        try loopback.connect();
        try fixture.submit(6, .{ .accept = .{ .listener = loopback.listener } });
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectError(error.PeerRefused, completions[0].result.accept);
        try testing.expectEqual(@as(u64, 1), fixture.io.peer_check.refused);
        try testing.expectEqual(user, fixture.io.peer_check.refused_last);
        try testing.expectEqual(@as(u32, 1), fixture.table.count());
        try expectClosedByPeer(loopback.client);
    }
}

test "both types: an accept into a full table closes the connection with TableFull" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var fillers: [fixture_table_size - 1]io.PeerId = undefined;
        for (&fillers) |*filler| filler.* = try fixture.table.acquire(fixture.remote);
        var loopback: Loopback = undefined;
        try loopback.open();
        defer loopback.close();
        try loopback.connect();
        try fixture.submit(7, .{ .accept = .{ .listener = loopback.listener } });
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectError(error.TableFull, completions[0].result.accept);
        try testing.expectEqual(@as(u64, 1), fixture.io.refused);
        try expectClosedByPeer(loopback.client);
        for (fillers) |filler| {
            closeFirst(&fixture.table, filler);
            try testing.expectEqual(fixture.remote, try fixture.table.release(filler));
        }
    }
}

test "epoll: the listener is made non-blocking, and an accept waits on it for an edge" {
    const fixture = try Fixture(Epoll).create();
    defer fixture.destroy();
    var loopback: Loopback = undefined;
    try loopback.open();
    defer loopback.close();
    try testing.expect((linux.fcntl(loopback.listener, linux.F.GETFL, 0) & linux.SOCK.NONBLOCK) == 0);
    try fixture.submit(5, .{ .accept = .{ .listener = loopback.listener } });
    try expectStuck(&fixture.io);
    try testing.expect((linux.fcntl(loopback.listener, linux.F.GETFL, 0) & linux.SOCK.NONBLOCK) != 0);
    // Parked on the listener, never retried without an edge.
    try testing.expect(fixture.io.accepts_waiting != none);
    try testing.expectEqual(@as(u32, 0), fixture.io.retry.count);
    try loopback.connect();
    var completions: [1]io.Completion = undefined;
    try pollUntil(&fixture.io, &completions, 1);
    const peer = try completions[0].result.accept;
    closeFirst(&fixture.table, peer);
    try fixture.io.release(peer);
}

test "epoll: a socket given to a new entry is registered again under its new id" {
    const fixture = try Fixture(Epoll).create();
    defer fixture.destroy();
    var buffer: [8]u8 = undefined;
    try fixture.submit(1, .{ .receive = .{ .peer = fixture.peer, .buffer = &buffer } });
    try expectStuck(&fixture.io);
    try fixture.submit(2, .{ .cancel = .{ .peer = fixture.peer } });
    var completions: [2]io.Completion = undefined;
    try pollUntil(&fixture.io, &completions, 2);
    // The same socket, a new id: its edges must now name the new one.
    const old = fixture.peer;
    try fixture.renew();
    try testing.expectEqual(old, fixture.io.registered[peerIndex(fixture.peer)]);
    try fixture.submit(3, .{ .receive = .{ .peer = fixture.peer, .buffer = &buffer } });
    try expectStuck(&fixture.io);
    try testing.expectEqual(fixture.peer, fixture.io.registered[peerIndex(fixture.peer)]);
    try writeAll(fixture.remote, "late");
    try pollUntil(&fixture.io, completions[0..1], 1);
    try testing.expectEqualStrings("late", buffer[0..try completions[0].result.receive]);
}

test "epoll: an undocumented shutdown errno counts as a failed drop and wakes nothing" {
    const Failing = struct {
        calls: u32 = 0,
        pub fn shutdown(self: *@This(), socket: io.Socket) linux.E {
            assert(socket >= 0);
            self.calls += 1;
            assert(self.calls <= constants.io_drop_attempts_max);
            return @fromBackingInt(4095);
        }
    };
    const fixture = try Fixture(Epoll).create();
    defer fixture.destroy();
    var buffer: [4]u8 = undefined;
    try fixture.submit(1, .{ .receive = .{ .peer = fixture.peer, .buffer = &buffer } });
    try expectStuck(&fixture.io);
    var failing: Failing = .{};
    var attempts: u32 = 0;
    while (attempts < constants.io_drop_attempts_max - 1) : (attempts += 1) {
        try fixture.io.dropThrough(Failing, &failing, fixture.peer);
    }
    try testing.expectError(error.DropsExhausted, fixture.io.dropThrough(Failing, &failing, fixture.peer));
    try testing.expectError(error.DropsExhausted, fixture.io.dropThrough(Failing, &failing, fixture.peer));
    try testing.expectEqual(constants.io_drop_attempts_max, failing.calls);
    try testing.expectEqual(@as(u64, constants.io_drop_attempts_max), fixture.io.drop_errno_undocumented_count);
    // The receive still waits on its connection, never queued to be tried again.
    try testing.expectEqual(@as(u32, 0), fixture.io.retry.count);
    try testing.expect(fixture.io.waiting[peerIndex(fixture.peer)] != none);
    try fixture.submit(2, .{ .cancel = .{ .peer = fixture.peer } });
    var completions: [2]io.Completion = undefined;
    try pollUntil(&fixture.io, &completions, 2);
    try fixture.renew();
}

/// A TCP connection over loopback, both ends held here: `server` as accepted, `client` as
/// connected. Unix sockets never reset, so a reset needs TCP.
const TcpPair = struct {
    server: linux.fd_t,
    client: linux.fd_t,

    fn open(self: *TcpPair) !void {
        const flags = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
        const listen_rc = linux.socket(linux.AF.INET, flags, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(listen_rc));
        const listener: linux.fd_t = @intCast(listen_rc);
        defer _ = linux.close(listener);
        var address: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f00_0001) };
        var length: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(listener, @ptrCast(&address), length)));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(listener, 1)));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(listener, @ptrCast(&address), &length)));
        const client_rc = linux.socket(linux.AF.INET, flags, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(client_rc));
        self.client = @intCast(client_rc);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.connect(self.client, @ptrCast(&address), length)));
        const accept_rc = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(accept_rc));
        self.server = @intCast(accept_rc);
        assert(self.server != self.client);
        assert(address.port != 0);
    }

    /// Closes the client with a zero linger, so the kernel sends a reset, not a close.
    fn reset(self: *TcpPair) !void {
        assert(self.client >= 0);
        const Linger = extern struct { onoff: i32, seconds: i32 };
        const linger: Linger = .{ .onoff = 1, .seconds = 0 };
        const rc = linux.setsockopt(self.client, linux.SOL.SOCKET, linux.SO.LINGER, @ptrCast(&linger), @sizeOf(Linger));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.close(self.client)));
        self.client = -1;
    }
};

test "both types: a peer that resets the connection mid-send fails the send with PeerDown" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var pair: TcpPair = undefined;
        try pair.open();
        defer _ = linux.close(pair.server);
        const peer = try fixture.table.acquire(pair.server);
        _ = try fillSendBuffer(pair.server);
        const stuck: [fill_chunk_bytes]u8 = @splat('s');
        try fixture.submit(101, .{ .send = .{ .peer = peer, .bytes = &stuck } });
        try expectStuck(&fixture.io);
        try pair.reset();
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(io.OperationId, 101), completions[0].id);
        try testing.expectError(error.PeerDown, completions[0].result.send);
        try testing.expectEqual(@as(u64, 0), fixture.io.send_errno_undocumented_count);
        closeFirst(&fixture.table, peer);
        try testing.expectEqual(pair.server, try fixture.table.release(peer));
    }
}

/// Polls until `want` completions have arrived, reading whatever `remote` has received
/// after each empty poll so sends parked on a full socket buffer can finish; or fails.
fn pollDraining(target: anytype, completions: []io.Completion, want: u32, remote: linux.fd_t) !void {
    assert(want > 0 and want <= completions.len);
    assert(remote >= 0);
    var scratch: [fill_chunk_bytes]u8 = undefined;
    var count: u32 = 0;
    var attempts: u32 = 0;
    while (count < want and attempts < poll_attempts_max) : (attempts += 1) {
        const got = target.poll(completions[count..want]);
        count += got;
        if (got > 0) continue;
        _ = linux.recvfrom(remote, &scratch, scratch.len, linux.MSG.DONTWAIT, null, null);
        pause();
    }
    assert(attempts <= poll_attempts_max);
    try testing.expectEqual(want, count);
}

/// Takes one entry per cancel the shares allow, each over `fixture.remote`, and submits a
/// cancel on each; the shares' cancels are then all in flight.
fn fillCancels(fixture: anytype, first: io.OperationId) ![cancel_entries]io.PeerId {
    assert(fixture.remote >= 0);
    assert(fixture.io.share.cancels_in_flight == 0);
    var peers: [cancel_entries]io.PeerId = undefined;
    var index: u32 = 0;
    while (index < cancel_entries) : (index += 1) {
        peers[index] = try fixture.table.acquire(fixture.remote);
        try fixture.submit(first + index, .{ .cancel = .{ .peer = peers[index] } });
    }
    try testing.expectEqual(cancel_entries, fixture.io.share.cancels_in_flight);
    return peers;
}

/// Gives back the entries `fillCancels` took, once their cancels have completed. The
/// entries share `fixture.remote`, so the table hands the socket back and nothing closes it.
fn releaseCancelled(fixture: anytype, peers: [cancel_entries]io.PeerId) !void {
    for (peers) |peer| {
        closeFirst(&fixture.table, peer);
        try testing.expectEqual(fixture.remote, try fixture.table.release(peer));
    }
    try testing.expectEqual(@as(u32, 0), fixture.io.share.cancels_in_flight);
    try testing.expectEqual(@as(u32, 1), fixture.table.count());
}

test "epoll: a full queue refuses a send and a cancel as QueueFull before their shares, and changes nothing" {
    const fixture = try Fixture(Epoll).create();
    defer fixture.destroy();
    var loopback: Loopback = undefined;
    try loopback.open();
    defer loopback.close();
    const sends_max = io.SlotShare.others_max;
    // Nothing is polled until the queue is full, so every operation sits in the retry
    // queue in the order it was submitted.
    var id: io.OperationId = 0;
    while (id < sends_max) : (id += 1) try fixture.submit(id, .{ .send = .{ .peer = fixture.peer, .bytes = "w" } });
    try testing.expectError(error.SlotsKeptForAccepts, fixture.submit(id, .{ .send = .{ .peer = fixture.peer, .bytes = "w" } }));
    try testing.expectEqual(sends_max, fixture.io.inFlight());
    try testing.expectEqual(@as(u64, sends_max), fixture.io.submitted);
    const accept_id: io.OperationId = sends_max;
    try fixture.submit(accept_id, .{ .accept = .{ .listener = loopback.listener } });
    const cancels_first: io.OperationId = accept_id + 1;
    const cancelled = try fillCancels(fixture, cancels_first);
    try testing.expectEqual(slots_count, fixture.io.inFlight());
    try testing.expectEqual(@as(u32, 0), fixture.io.free_count);

    const submitted_before = fixture.io.submitted;
    const share_before = fixture.io.share;
    const retry_before = fixture.io.retry.count;
    const entry_before = fixture.table.get(fixture.peer).*;
    const refused_id: io.OperationId = cancels_first + cancel_entries;
    // A send meets the full queue and its full share; the full queue is the one reported.
    try testing.expectError(error.QueueFull, fixture.submit(refused_id, .{ .send = .{ .peer = fixture.peer, .bytes = "w" } }));
    // So does a cancel, its own share full too, and the refusal marks no entry cancelled.
    try testing.expectError(error.QueueFull, fixture.submit(refused_id, .{ .cancel = .{ .peer = fixture.peer } }));
    try testing.expectEqual(submitted_before, fixture.io.submitted);
    try testing.expectEqual(share_before, fixture.io.share);
    try testing.expectEqual(retry_before, fixture.io.retry.count);
    try testing.expectEqual(entry_before, fixture.table.get(fixture.peer).*);
    try testing.expectEqual(@as(u32, 0), fixture.io.free_count);

    // Polling, with the far end drained, finishes the sends and the cancels, each once;
    // the accept waits for a client.
    const completions = try testing.allocator.alloc(io.Completion, slots_count);
    defer testing.allocator.free(completions);
    const finished: u32 = sends_max + cancel_entries;
    try pollDraining(&fixture.io, completions, finished, fixture.remote);
    const seen = try testing.allocator.alloc(bool, finished);
    defer testing.allocator.free(seen);
    @memset(seen, false);
    for (completions[0..finished]) |completion| {
        try testing.expect(completion.id != accept_id and completion.id < refused_id);
        const slot: u32 = @intCast(if (completion.id < accept_id) completion.id else completion.id - 1);
        try testing.expect(!seen[slot]);
        seen[slot] = true;
        if (completion.id < accept_id) {
            try testing.expectEqual(@as(u32, 1), try completion.result.send);
        } else {
            try testing.expectEqual(@as(u32, 0), completion.result.cancel);
        }
    }
    try testing.expectEqual(@as(u32, 1), fixture.io.inFlight());
    try releaseCancelled(fixture, cancelled);
    try loopback.connect();
    try pollUntil(&fixture.io, completions, 1);
    try testing.expectEqual(accept_id, completions[0].id);
    const accepted = try completions[0].result.accept;
    closeFirst(&fixture.table, accepted);
    try fixture.io.release(accepted);
    try testing.expectEqual(@as(u32, 0), fixture.io.inFlight());
    try testing.expectEqual(fixture.io.submitted, fixture.io.completed);
}

test "both types: past the cancels' share a cancel is refused with CancelsFull and changes nothing" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        const first: io.OperationId = 100;
        const cancelled = try fillCancels(fixture, first);
        const in_flight_before = fixture.io.inFlight();
        const submitted_before = fixture.io.submitted;
        const share_before = fixture.io.share;
        const entry_before = fixture.table.get(fixture.peer).*;
        const refused_id: io.OperationId = first + cancel_entries;
        try testing.expectError(error.CancelsFull, fixture.submit(refused_id, .{ .cancel = .{ .peer = fixture.peer } }));
        try testing.expectEqual(in_flight_before, fixture.io.inFlight());
        try testing.expectEqual(submitted_before, fixture.io.submitted);
        try testing.expectEqual(share_before, fixture.io.share);
        // The refused cancel marks nothing: the entry still takes a send.
        try testing.expectEqual(entry_before, fixture.table.get(fixture.peer).*);

        var completions: [cancel_entries]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, cancel_entries);
        var seen: [cancel_entries]bool = @splat(false);
        for (completions) |completion| {
            try testing.expect(completion.id >= first and completion.id < first + cancel_entries);
            const slot: u32 = @intCast(completion.id - first);
            try testing.expect(!seen[slot]);
            seen[slot] = true;
            try testing.expectEqual(@as(u32, 0), completion.result.cancel);
        }
        try releaseCancelled(fixture, cancelled);
        try fixture.submit(refused_id + 1, .{ .send = .{ .peer = fixture.peer, .bytes = "x" } });
        try pollUntil(&fixture.io, completions[0..1], 1);
        try testing.expectEqual(refused_id + 1, completions[0].id);
        try testing.expectEqual(@as(u32, 1), try completions[0].result.send);
    }
}

test "both types: a poll takes no more completions than its buffer holds; the rest wait" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        try fixture.submit(1, .{ .send = .{ .peer = fixture.peer, .bytes = "a" } });
        try fixture.submit(2, .{ .send = .{ .peer = fixture.peer, .bytes = "b" } });
        try fixture.submit(3, .{ .send = .{ .peer = fixture.peer, .bytes = "c" } });
        var seen: [4]bool = @splat(false);
        var round: u32 = 0;
        while (round < 3) : (round += 1) {
            var one: [1]io.Completion = undefined;
            try pollUntil(&fixture.io, &one, 1);
            const id = one[0].id;
            try testing.expect(id >= 1 and id <= 3);
            try testing.expect(!seen[@intCast(id)]);
            seen[@intCast(id)] = true;
            // The epoll type hands completions back in the order they finished, and sends
            // queued on one connection finish in the order they were submitted.
            if (IO == Epoll) try testing.expectEqual(@as(io.OperationId, round + 1), id);
            try testing.expectEqual(@as(u32, 1), try one[0].result.send);
            try testing.expectEqual(3 - (round + 1), fixture.io.inFlight());
        }
        var none_left: [1]io.Completion = undefined;
        try testing.expectEqual(@as(u32, 0), fixture.io.poll(&none_left));
        var received: [4]u8 = undefined;
        const rc = linux.read(fixture.remote, &received, received.len);
        try testing.expectEqualStrings("abc", received[0..rc]);
    }
}

test "both types: release refuses while a send is in flight, then frees the entry and closes its socket" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var fds: [2]linux.fd_t = undefined;
        const flags = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, flags, 0, &fds)));
        defer _ = linux.close(fds[1]);
        const other = try fixture.table.acquire(fds[0]);
        try fixture.submit(1, .{ .send = .{ .peer = other, .bytes = "x" } });
        // In flight: refused, and nothing changed, the socket still open.
        closeFirst(&fixture.table, other);
        try testing.expectError(error.OperationsInFlight, fixture.io.release(other));
        try testing.expect(fixture.table.lookup(other) != null);
        try testing.expectEqual(@as(u64, 0), fixture.io.released);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(fds[0], linux.F.GETFD, 0)));
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(u32, 1), try completions[0].result.send);
        try fixture.io.release(other);
        // The entry is free, its id stale, and the socket closed: the far end reads the
        // byte, then end of stream.
        try testing.expectEqual(@as(?*const connections.Entry, null), fixture.table.lookup(other));
        try testing.expectEqual(@as(u64, 1), fixture.io.released);
        try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fds[0], linux.F.GETFD, 0)));
        var byte: [2]u8 = undefined;
        try testing.expectEqual(@as(usize, 1), linux.read(fds[1], &byte, byte.len));
        try testing.expectEqual(@as(usize, 0), linux.read(fds[1], &byte, byte.len));
        try testing.expectEqual(@as(u64, 0), fixture.io.close_errno_undocumented_count);
    }
}

/// A TCP listener on the loopback address, at a port the kernel picks, for the connect tests.
const TcpListener = struct {
    socket: linux.fd_t,
    port: u16,

    /// Listens with `backlog`; with 0, one connection the listener hasn't accepted fills it,
    /// and the kernel then drops every SYN, so the next connect waits for an answer.
    fn open(self: *TcpListener, backlog: u31) !void {
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        self.socket = @intCast(rc);
        errdefer _ = linux.close(self.socket);
        var bound: linux.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        var length: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(self.socket, @ptrCast(&bound), length)));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(self.socket, backlog)));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(self.socket, @ptrCast(&bound), &length)));
        self.port = std.mem.bigToNative(u16, bound.port);
        try testing.expect(self.port > 0);
    }

    fn address(self: *const TcpListener) io.Address {
        return io.Address.ipv4(.{ 127, 0, 0, 1 }, self.port);
    }

    /// Takes the connection a connect made, waiting for it: it has arrived by now.
    fn take(self: *const TcpListener) !linux.fd_t {
        const rc = linux.accept4(self.socket, null, null, linux.SOCK.CLOEXEC);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        return @intCast(rc);
    }

    fn close(self: *TcpListener) void {
        _ = linux.close(self.socket);
        self.socket = -1;
    }
};

/// A connect of the kind the pools make, to `address`, with `timeout_ns`.
fn connectTo(address: io.Address, timeout_ns: u64) io.Operation {
    return .{ .connect = .{ .address = address, .timeout_ns = timeout_ns } };
}

/// Releases a connection a connect made, as its pool would, and closes its socket.
fn releaseConnected(table: *connections.Table, peer: io.PeerId) !void {
    closeFirst(table, peer);
    const socket = try table.release(peer);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.close(socket)));
}

test "both types: a connect to a listener takes a table entry for a socket that carries bytes" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var listener: TcpListener = undefined;
        try listener.open(4);
        defer listener.close();
        try fixture.submit(1, connectTo(listener.address(), std.time.ns_per_s));
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        const peer = try completions[0].result.connect;
        try testing.expectEqual(@as(u32, 2), fixture.table.count());
        try testing.expectEqual(@as(u32, 0), fixture.io.connects.in_use);
        const server = try listener.take();
        defer _ = linux.close(server);
        // The connected socket is an ordinary peer: a send on it reaches the listener's end.
        try fixture.submit(2, .{ .send = .{ .peer = peer, .bytes = "PING" } });
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(u32, 4), try completions[0].result.send);
        var bytes: [4]u8 = undefined;
        try testing.expectEqual(@as(usize, 4), linux.read(server, &bytes, bytes.len));
        try testing.expectEqualStrings("PING", &bytes);
        // A receive with nothing to read waits; the listener's answer then reaches it, so
        // the socket's edges now go to its peer, not to the finished connect.
        var answer: [4]u8 = undefined;
        try fixture.submit(3, .{ .receive = .{ .peer = peer, .buffer = &answer } });
        try expectStuck(&fixture.io);
        try testing.expectEqual(@as(usize, 4), linux.write(server, "PONG", 4));
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectEqual(@as(u32, 4), try completions[0].result.receive);
        try testing.expectEqualStrings("PONG", &answer);
        try releaseConnected(&fixture.table, peer);
    }
}

test "both types: a connect to a port nobody listens on is refused, and its socket closed" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var listener: TcpListener = undefined;
        try listener.open(4);
        const address = listener.address();
        // Nothing listens on the port any more, so the kernel answers the SYN with a reset.
        listener.close();
        try fixture.submit(1, connectTo(address, std.time.ns_per_s));
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectError(error.Refused, completions[0].result.connect);
        try testing.expectEqual(@as(u32, 1), fixture.table.count());
        try testing.expectEqual(@as(u32, 0), fixture.io.connects.in_use);
        try testing.expectEqual(@as(u64, 0), fixture.io.connects.expired_count);
    }
}

test "both types: a connect nobody answers ends at its deadline as TimedOut" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var listener: TcpListener = undefined;
        try listener.open(0);
        defer listener.close();
        // One connection the listener never accepts fills its queue.
        const filler = try socketTcp();
        defer _ = linux.close(filler);
        const filler_address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, listener.port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.connect(filler, @ptrCast(&filler_address), @sizeOf(linux.sockaddr.in))));
        const timeout_ns: u64 = 50 * std.time.ns_per_ms;
        const submitted_at = fixture.io.now();
        try fixture.submit(1, connectTo(listener.address(), timeout_ns));
        try expectStuck(&fixture.io);
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectError(error.TimedOut, completions[0].result.connect);
        try testing.expect(fixture.io.now() - submitted_at >= timeout_ns);
        try testing.expectEqual(@as(u64, 1), fixture.io.connects.expired_count);
        try testing.expectEqual(@as(u32, 1), fixture.table.count());
        try testing.expectEqual(@as(u32, 0), fixture.io.connects.in_use);
    }
}

test "both types: a connect into a full table closes its connection with TableFull" {
    inline for (both) |IO| {
        const fixture = try Fixture(IO).create();
        defer fixture.destroy();
        var fillers: [fixture_table_size - 1]io.PeerId = undefined;
        for (&fillers) |*filler| filler.* = try fixture.table.acquire(fixture.remote);
        var listener: TcpListener = undefined;
        try listener.open(4);
        defer listener.close();
        try fixture.submit(1, connectTo(listener.address(), std.time.ns_per_s));
        var completions: [1]io.Completion = undefined;
        try pollUntil(&fixture.io, &completions, 1);
        try testing.expectError(error.TableFull, completions[0].result.connect);
        try testing.expectEqual(@as(u32, 0), fixture.io.connects.in_use);
        try testing.expectEqual(@as(u64, 1), fixture.io.connects.table_full_count);
        // The listener's end sees the connection closed at once.
        const server = try listener.take();
        defer _ = linux.close(server);
        var byte: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), linux.read(server, &byte, 1));
        for (fillers) |filler| {
            closeFirst(&fixture.table, filler);
            _ = try fixture.table.release(filler);
        }
    }
}

/// A classic BPF instruction, as seccomp filters take them (`struct sock_filter`).
const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
/// A filter program (`struct sock_fprog`).
const SockFprog = extern struct { len: u16, filter: [*]const SockFilter };

/// Makes every socket(2) call on the calling thread fail with `err`, as a container's
/// profile or an LSM would, and lets every other call through. The filter binds this thread
/// alone (no TSYNC) and ends with it, so a test runs it on a thread of its own.
fn refuseSockets(err: linux.E) !void {
    assert(err != .SUCCESS);
    assert(@backingInt(err) <= 0xffff); // SECCOMP_RET_DATA holds 16 bits.
    const bpf = linux.BPF;
    const load: u16 = bpf.LD | bpf.W | bpf.ABS;
    const equal: u16 = bpf.JMP | bpf.JEQ | bpf.K;
    const filter = [_]SockFilter{
        .{ .code = load, .jt = 0, .jf = 0, .k = @offsetOf(linux.SECCOMP.data, "nr") },
        .{ .code = equal, .jt = 0, .jf = 1, .k = @intCast(@backingInt(linux.SYS.socket)) },
        .{ .code = bpf.RET | bpf.K, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ERRNO | @as(u32, @backingInt(err)) },
        .{ .code = bpf.RET | bpf.K, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ALLOW },
    };
    const program: SockFprog = .{ .len = filter.len, .filter = &filter };
    // Without it an unprivileged thread may not install a filter.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &program)));
}

test "both types: a connect whose socket is refused completes untried with its error" {
    const Case = struct { err: linux.E, result: io.ConnectError, counted: u64 };
    const cases = [_]Case{
        .{ .err = .ACCES, .result = error.Unreachable, .counted = 0 },
        .{ .err = .PERM, .result = error.Unreachable, .counted = 0 },
        .{ .err = .NOENT, .result = error.Backpressure, .counted = 1 },
    };
    inline for (both) |IO| {
        const Submitter = struct {
            /// Submits one connect from a thread whose socket(2) fails with `err`.
            fn run(fixture: *Fixture(IO), err: linux.E, result: *anyerror!void) void {
                result.* = refuseSockets(err);
                if (result.*) |_| {
                    const address = io.Address.ipv4(.{ 127, 0, 0, 1 }, 9);
                    result.* = fixture.submit(1, connectTo(address, std.time.ns_per_s));
                } else |_| {}
            }
        };
        for (cases) |case| {
            const fixture = try Fixture(IO).create();
            defer fixture.destroy();
            var submitted: anyerror!void = error.NotRun;
            const thread = try std.Thread.spawn(.{}, Submitter.run, .{ fixture, case.err, &submitted });
            thread.join();
            try submitted;
            var completions: [1]io.Completion = undefined;
            try pollUntil(&fixture.io, &completions, 1);
            try testing.expectError(case.result, completions[0].result.connect);
            try testing.expectEqual(@as(u32, 1), fixture.table.count());
            try testing.expectEqual(@as(u32, 0), fixture.io.connects.in_use);
            try testing.expectEqual(case.counted, fixture.io.connects.errno_undocumented_count);
            const last: linux.E = if (case.counted == 0) .SUCCESS else case.err;
            try testing.expectEqual(last, fixture.io.connects.errno_undocumented_last);
        }
    }
}

/// A blocking TCP socket for a test's own client end.
fn socketTcp() !linux.fd_t {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    return @intCast(rc);
}
