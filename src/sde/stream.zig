//! One static data download, read as it arrives (roadmap core 70): the worker's side.
//!
//! Job:
//!   An outgoing worker (src/net/pool.zig) hands this the reply's reader once its request
//!   is sent. This reads the status and the headers the loader needs (Location, ETag),
//!   then the body, inflating it in a fixed window when it is gzip. An index is kept
//!   whole; a table is split into lines, each line parsed into a row, and every
//!   `batch_rows_max` rows the worker hands the batch to the loop and waits until the loop
//!   has taken it. The last batch is handed over only once the body has ended cleanly
//!   (gzip's own check and length, and TLS's close_notify), so no table is ever whole
//!   that wasn't.
//!
//! Inputs:
//!   The reply's bytes: untrusted. A header line longer than the TLS reader's buffer, a
//!   line longer than `line_size_max`, an index longer than `index_size_max`, chunked
//!   framing, bad gzip and a bad record are each a named error.
//!
//! Outputs:
//!   `head` and either `index_text` or a run of batches, through `handoff`; the error that
//!   ended a stream in `failure`. The loop and the worker share a `Stream` only through
//!   `state`: the worker writes the batch while `filling` and stores `full` with release
//!   ordering; the loop reads it after an acquire load of `full`, and gives it back with
//!   `filling`.
//!
//! Limits (src/constants.zig):
//!   sde_line_size_max, sde_batch_rows_max, sde_index_size_max, sde_header_size_max,
//!   sde_stream_timeout_ms.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("../constants.zig");
const tables = @import("tables.zig");
const records = @import("records.zig");
const index = @import("index.zig");
const tls = @import("../net/tls.zig");

pub const line_size_max = constants.sde_line_size_max;
pub const batch_rows_max = constants.sde_batch_rows_max;
pub const index_size_max = constants.sde_index_size_max;
pub const header_size_max = constants.sde_header_size_max;
pub const timeout_ms = constants.sde_stream_timeout_ms;
/// Records one table may hold. Reason: types, the largest, has some 50,000.
pub const records_max: u32 = 2_000_000;
/// The reader buffer under a chunked body. Reason: one TLS record and more.
const chunk_buffer_size: u32 = 64 * 1024;
/// Most trailer lines after a chunked body's last chunk.
const trailers_max: u32 = 64;
/// How long the worker sleeps between looks at a batch it handed over.
const wait_step_ns: u64 = std.time.ns_per_ms;
/// Distinct unknown blueprint activities a load names. Reason: CCP adds one in years.
pub const unknown_activities_max: u32 = 4;

comptime {
    assert(batch_rows_max > 0);
    assert(line_size_max >= 1024);
    assert(records_max / batch_rows_max < std.math.maxInt(u32));
}

pub const Mode = enum { index, table };

pub const Error = records.Error || error{
    /// The status line or a header isn't HTTP/1.1's, or the headers run past their bound.
    HeadInvalid,
    /// A chunked body's framing is bad: a chunk size that isn't hex, a chunk not ended
    /// by CRLF, or trailers past their bound.
    ChunkInvalid,
    /// The body isn't valid gzip, or ends before gzip's trailer.
    GzipInvalid,
    /// A line is longer than `line_size_max`.
    LineTooLong,
    /// The index is longer than `index_size_max`.
    IndexTooLarge,
    /// The table has more than `records_max` records.
    RecordsTooMany,
    /// The table ended cleanly with no records. Stored, it would delete every row the
    /// app holds, and its version would keep the table from being read again.
    TableEmpty,
    /// The connection failed or ended without close_notify.
    ConnectionFailed,
    /// The stream ran past its deadline.
    Timeout,
    /// The loop gave the stream up.
    Cancelled,
};

pub const State = enum(u32) { filling, full, cancelled };

pub const Head = struct {
    status: u16 = 0,
    location: [index.path_size_max]u8 = undefined,
    location_len: u32 = 0,
    etag: index.Token = .{},
    chunked: bool = false,
};

pub const Stream = struct {
    mode: Mode = .index,
    table: tables.Table = .types,
    deadline_ns: u64 = 0,
    head: Head = .{},
    index_text: [index_size_max]u8 = undefined,
    index_len: u32 = 0,
    rows: [batch_rows_max]records.Row = undefined,
    rows_len: u32 = 0,
    /// The rows of the batch handed over, set before `handoff` and kept until the next.
    handed: u32 = 0,
    /// The batch handed over is the table's last: the body ended cleanly after it.
    last: bool = false,
    records: u32 = 0,
    seen: records.Seen = .empty,
    /// The blueprint activities of the table the app doesn't know, each named once, to be
    /// logged: the first `unknown_activities_max` distinct ones.
    unknown_activities: [unknown_activities_max][tables.member_name_size_max]u8 = undefined,
    unknown_activity_lens: [unknown_activities_max]u32 = @splat(0),
    unknown_activities_len: u32 = 0,
    failure: ?Error = null,
    state: std.atomic.Value(State) = .init(.filling),
    line: [line_size_max]u8 = undefined,
    window: [std.compress.flate.max_window_len]u8 = undefined,
    chunk_buffer: [chunk_buffer_size]u8 = undefined,
    /// Called by the worker with a batch in `rows`; returns once the loop has taken it.
    handoff: *const fn (*Stream) Error!void = waitTaken,

    /// Sets up a stream in place, its buffers left undefined: no large value is copied.
    pub fn init(stream: *Stream) void {
        stream.mode = .index;
        stream.table = .types;
        stream.deadline_ns = 0;
        stream.head = .{};
        stream.index_len = 0;
        stream.rows_len = 0;
        stream.handed = 0;
        stream.last = false;
        stream.records = 0;
        stream.seen = .empty;
        stream.unknown_activities_len = 0;
        stream.failure = null;
        stream.state = .init(.filling);
        stream.handoff = waitTaken;
        assert(stream.state.load(.acquire) == .filling);
        assert(stream.handed == 0);
    }

    /// Sets the stream up for one download, on the loop's thread, before it is submitted.
    pub fn begin(stream: *Stream, mode: Mode, table: tables.Table, now_ns: u64) void {
        assert(stream.state.load(.acquire) != .full);
        assert(now_ns > 0);
        stream.mode = mode;
        stream.table = table;
        stream.deadline_ns = now_ns + @as(u64, timeout_ms) * std.time.ns_per_ms;
        stream.head = .{};
        stream.index_len = 0;
        stream.rows_len = 0;
        stream.handed = 0;
        stream.last = false;
        stream.records = 0;
        stream.seen = .empty;
        stream.unknown_activities_len = 0;
        stream.failure = null;
        stream.state.store(.filling, .release);
    }

    /// Reads the whole reply from `reader`: the worker's side. Returns the records read
    /// (an index: its length).
    pub fn consume(stream: *Stream, reader: *std.Io.Reader) Error!u32 {
        assert(stream.deadline_ns > 0);
        assert(stream.failure == null);
        const result = stream.consumeInner(reader);
        if (result) |count| return count else |err| {
            stream.failure = err;
            return err;
        }
    }

    fn consumeInner(stream: *Stream, reader: *std.Io.Reader) Error!u32 {
        assert(stream.rows_len == 0);
        assert(stream.records == 0);
        try readHead(reader, &stream.head);
        if (stream.head.status != 200) return 0;
        var dechunk: Dechunk = .init(reader, &stream.chunk_buffer);
        const source = if (stream.head.chunked) &dechunk.interface else reader;
        const result = stream.inflated(source);
        if (result) |count| return count else |err| {
            // A chunk's own framing error reads as a failed read above it: name it.
            if (stream.head.chunked) if (dechunk.failure) |failure| return failure;
            return err;
        }
    }

    fn inflated(stream: *Stream, source: *std.Io.Reader) Error!u32 {
        assert(stream.head.status == 200);
        assert(source.buffer.len > 0);
        const magic = source.peek(2) catch |err| switch (err) {
            error.EndOfStream => &[_]u8{},
            error.ReadFailed => return error.ConnectionFailed,
        };
        const gzip = magic.len == 2 and magic[0] == 0x1f and magic[1] == 0x8b;
        if (!gzip) return stream.body(source, null);
        var decompress: std.compress.flate.Decompress = .init(source, .gzip, &stream.window);
        return stream.body(&decompress.reader, &decompress);
    }

    fn body(stream: *Stream, reader: *std.Io.Reader, decompress: ?*std.compress.flate.Decompress) Error!u32 {
        assert(stream.index_len == 0);
        assert(reader.buffer.len > 0 or decompress == null);
        var check: Check = .{ .decompress = decompress };
        return switch (stream.mode) {
            .index => stream.readIndex(reader, &check) catch |err| return mapRead(err, decompress),
            .table => stream.readTable(reader, &check) catch |err| return mapRead(err, decompress),
        };
    }

    fn readIndex(stream: *Stream, reader: *std.Io.Reader, check: *Check) (Error || error{ReadFailed})!u32 {
        assert(stream.mode == .index);
        assert(stream.index_len == 0);
        const length = try reader.readSliceShort(&stream.index_text);
        if (length == stream.index_text.len) {
            if (reader.peekByte()) |_| return error.IndexTooLarge else |err| switch (err) {
                error.EndOfStream => {},
                error.ReadFailed => return error.ReadFailed,
            }
        }
        stream.index_len = @intCast(length);
        check.update(stream.index_text[0..length]);
        try check.verify();
        assert(stream.index_len <= index_size_max);
        return stream.index_len;
    }

    fn readTable(stream: *Stream, reader: *std.Io.Reader, check: *Check) (Error || error{ReadFailed})!u32 {
        assert(stream.mode == .table);
        assert(stream.rows_len == 0);
        var lines: u32 = 0;
        while (lines <= records_max) : (lines += 1) {
            const line = (try nextLine(reader, &stream.line, check)) orelse break;
            if (line.len == 0) continue;
            if (stream.records == records_max) return error.RecordsTooMany;
            const row = &stream.rows[stream.rows_len];
            try records.parse(stream.table, line, row, &stream.seen);
            // CCP's placeholder: no table keeps it.
            if (row.id == 0) continue;
            stream.rows_len += 1;
            stream.records += 1;
            if (row.unknown_activity_len > 0) stream.noteUnknown(row.unknown_activity[0..row.unknown_activity_len]);
            if (stream.rows_len == stream.table.batchRows()) try stream.hand(false);
        } else return error.RecordsTooMany;
        try check.verify();
        if (stream.records == 0) return error.TableEmpty;
        try stream.hand(true);
        assert(stream.rows_len == 0);
        return stream.records;
    }

    /// Keeps an unknown activity's name, unless kept already or the list is full.
    fn noteUnknown(stream: *Stream, name: []const u8) void {
        assert(name.len > 0 and name.len <= tables.member_name_size_max);
        assert(stream.unknown_activities_len <= unknown_activities_max);
        for (0..stream.unknown_activities_len) |at| {
            if (std.mem.eql(u8, stream.unknownActivity(@intCast(at)), name)) return;
        }
        if (stream.unknown_activities_len == unknown_activities_max) return;
        const at = stream.unknown_activities_len;
        @memcpy(stream.unknown_activities[at][0..name.len], name);
        stream.unknown_activity_lens[at] = @intCast(name.len);
        stream.unknown_activities_len += 1;
    }

    pub fn unknownActivity(stream: *const Stream, at: u32) []const u8 {
        assert(at < stream.unknown_activities_len);
        assert(stream.unknown_activity_lens[at] <= tables.member_name_size_max);
        return stream.unknown_activities[at][0..stream.unknown_activity_lens[at]];
    }

    fn hand(stream: *Stream, last: bool) Error!void {
        assert(stream.rows_len <= stream.table.batchRows());
        assert(stream.rows_len == stream.table.batchRows() or last);
        assert(stream.records >= stream.rows_len);
        stream.last = last;
        stream.handed = stream.rows_len;
        try stream.handoff(stream);
        stream.rows_len = 0;
    }

    /// The worker's side as the outgoing pool calls it (`tls.Sink`).
    pub fn sink(stream: *Stream) tls.Sink {
        assert(stream.deadline_ns > 0);
        assert(stream.failure == null);
        return .{ .context = stream, .consume = consumeSink, .deadline_ns = stream.deadline_ns };
    }

    /// The loop's side: the batch waiting to be taken, if one is.
    pub fn batch(stream: *Stream) ?[]const records.Row {
        // `handed` is the worker's, but read only after the acquire load of `full` below.
        assert(stream.deadline_ns > 0);
        if (stream.state.load(.acquire) != .full) return null;
        assert(stream.mode == .table);
        assert(stream.handed <= batch_rows_max);
        return stream.rows[0..stream.handed];
    }

    /// The loop's side: gives a batch it has copied back to the worker.
    pub fn taken(stream: *Stream) void {
        assert(stream.state.load(.acquire) == .full);
        assert(stream.mode == .table);
        stream.state.store(.filling, .release);
    }

    /// The loop's side: the worker stops at its next batch.
    pub fn cancel(stream: *Stream) void {
        assert(stream.deadline_ns > 0);
        stream.state.store(.cancelled, .release);
        assert(stream.state.load(.acquire) == .cancelled);
    }
};

fn consumeSink(context: *anyopaque, reader: *std.Io.Reader) tls.FetchError!u32 {
    const stream: *Stream = @ptrCast(@alignCast(context));
    assert(stream.deadline_ns > 0);
    assert(stream.failure == null);
    return stream.consume(reader) catch |err| switch (err) {
        error.Timeout => error.Timeout,
        error.ConnectionFailed => error.ConnectionFailed,
        error.Cancelled => error.Stopped,
        else => error.StreamFailed,
    };
}

/// The worker waits for the loop to take its batch, until the stream's deadline.
fn waitTaken(stream: *Stream) Error!void {
    assert(stream.state.load(.acquire) != .full);
    assert(stream.deadline_ns > 0);
    if (stream.state.cmpxchgStrong(.filling, .full, .acq_rel, .acquire)) |_| return error.Cancelled;
    const steps_max = @as(u64, timeout_ms) * (std.time.ns_per_ms / wait_step_ns) + 1;
    var steps: u64 = 0;
    while (steps < steps_max) : (steps += 1) {
        switch (stream.state.load(.acquire)) {
            .filling => return,
            .cancelled => return error.Cancelled,
            .full => {},
        }
        if (nowNs() >= stream.deadline_ns) return giveBack(stream);
        const pause: linux.timespec = .{ .sec = 0, .nsec = @intCast(wait_step_ns) };
        _ = linux.nanosleep(&pause, null);
    }
    return giveBack(stream);
}

/// The worker stops waiting: the batch is no longer the loop's to take, unless the loop
/// took it or gave the stream up meanwhile.
fn giveBack(stream: *Stream) Error {
    assert(stream.deadline_ns > 0);
    if (stream.state.cmpxchgStrong(.full, .filling, .acq_rel, .acquire)) |state| {
        if (state == .filling) return error.Timeout;
        assert(state == .cancelled);
        return error.Cancelled;
    }
    assert(stream.state.load(.acquire) != .full);
    return error.Timeout;
}

fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    const rc = linux.clock_gettime(.MONOTONIC, &ts);
    assert(linux.errno(rc) == .SUCCESS);
    assert(ts.sec >= 0);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// A chunked body (RFC 9112, section 7.1), read as a plain one. Each read gives bytes of
/// the current chunk; at a chunk's end its CRLF is taken and the next size read; the last
/// chunk's trailers are read and dropped.
const Dechunk = struct {
    interface: std.Io.Reader,
    input: *std.Io.Reader,
    left: u64 = 0,
    ended: bool = false,
    failure: ?Error = null,

    fn init(input: *std.Io.Reader, buffer: []u8) Dechunk {
        assert(buffer.len > 0);
        assert(input.buffer.len > 0);
        return .{ .interface = .{ .vtable = &.{ .stream = streamChunk }, .buffer = buffer, .seek = 0, .end = 0 }, .input = input };
    }

    fn streamChunk(interface: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Dechunk = @alignCast(@fieldParentPtr("interface", interface));
        assert(!self.ended or self.left == 0);
        if (self.failure != null) return error.ReadFailed;
        if (self.ended) return error.EndOfStream;
        if (self.left == 0) {
            self.left = self.nextSize() catch |err| return self.fail(err);
            if (self.left == 0) {
                self.trailers() catch |err| return self.fail(err);
                self.ended = true;
                return error.EndOfStream;
            }
        }
        const count = self.input.stream(writer, limit.min(.limited64(self.left))) catch |err| switch (err) {
            error.EndOfStream => return self.fail(error.ConnectionFailed),
            error.ReadFailed => return self.fail(error.ConnectionFailed),
            error.WriteFailed => return error.WriteFailed,
        };
        assert(count <= self.left);
        self.left -= count;
        if (self.left == 0) {
            const end = self.input.takeArray(2) catch return self.fail(error.ConnectionFailed);
            if (!std.mem.eql(u8, end, "\r\n")) return self.fail(error.ChunkInvalid);
        }
        return count;
    }

    fn fail(self: *Dechunk, err: Error) error{ReadFailed} {
        assert(self.failure == null);
        assert(@intFromError(err) != 0);
        self.failure = err;
        return error.ReadFailed;
    }

    /// The next chunk's size: hex digits, then any extensions, then CRLF.
    fn nextSize(self: *Dechunk) Error!u64 {
        assert(self.left == 0);
        const line = try self.takeLine();
        const digits = line[0 .. std.mem.findScalar(u8, line, ';') orelse line.len];
        const text = std.mem.trimEnd(u8, digits, " \t");
        if (text.len == 0 or text.len > 15) return error.ChunkInvalid;
        const size = std.fmt.parseInt(u64, text, 16) catch return error.ChunkInvalid;
        assert(size < 1 << 60);
        return size;
    }

    fn trailers(self: *Dechunk) Error!void {
        assert(self.left == 0);
        assert(!self.ended);
        var lines: u32 = 0;
        while (lines < trailers_max) : (lines += 1) {
            if ((try self.takeLine()).len == 0) return;
        }
        return error.ChunkInvalid;
    }

    /// One CRLF-ended line of the framing, without its CRLF.
    fn takeLine(self: *Dechunk) Error![]const u8 {
        assert(self.failure == null);
        const raw = self.input.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.ReadFailed, error.EndOfStream => return error.ConnectionFailed,
            error.StreamTooLong => return error.ChunkInvalid,
        };
        if (raw.len < 2 or raw[raw.len - 2] != '\r') return error.ChunkInvalid;
        assert(raw[raw.len - 1] == '\n');
        return raw[0 .. raw.len - 2];
    }
};

/// gzip's own check, which std's inflater reads but leaves to its caller: the CRC-32 and
/// the length, modulo 2^32, of everything inflated.
const Check = struct {
    decompress: ?*std.compress.flate.Decompress,
    crc: std.hash.Crc32 = .init(),
    size: u32 = 0,

    fn update(check: *Check, bytes: []const u8) void {
        assert(bytes.len <= index_size_max);
        check.crc.update(bytes);
        check.size +%= @truncate(bytes.len);
    }

    /// At the body's end: fails unless an inflated body's trailer matches what came out.
    fn verify(check: *const Check) Error!void {
        const decompress = check.decompress orelse return;
        assert(decompress.container_metadata == .gzip);
        const trailer = decompress.container_metadata.gzip;
        if (trailer.crc != check.crc.final() or trailer.count != check.size) return error.GzipInvalid;
        assert(trailer.count == check.size);
        // One member only: anything after it (a second member, or junk) is never taken as
        // the end of the table.
        if (decompress.input.peekByte()) |_| return error.GzipInvalid else |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => return error.ConnectionFailed,
        }
    }
};

/// A read error from the body: a failure of the connection under gzip, or of gzip itself.
fn mapRead(err: (Error || error{ReadFailed}), decompress: ?*std.compress.flate.Decompress) Error {
    assert(@intFromError(err) != 0);
    const failure = switch (err) {
        error.ReadFailed => if (decompress) |d| switch (d.err orelse error.ReadFailed) {
            error.ReadFailed => error.ConnectionFailed,
            else => error.GzipInvalid,
        } else error.ConnectionFailed,
        else => |other| other,
    };
    assert(failure != error.ReadFailed);
    return failure;
}

/// The next line, without its newline, or null at the end; a line longer than `out` is
/// refused.
fn nextLine(reader: *std.Io.Reader, out: []u8, check: *Check) (Error || error{ReadFailed})!?[]const u8 {
    assert(out.len == line_size_max);
    var writer: std.Io.Writer = .fixed(out);
    // One past the buffer: a line of exactly `out.len` stops at its newline, and a longer
    // one fails the write.
    const length = reader.streamDelimiterLimit(&writer, '\n', .limited(out.len + 1)) catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
        error.StreamTooLong, error.WriteFailed => return error.LineTooLong,
    };
    assert(length == writer.end);
    check.update(out[0..length]);
    if (reader.peekByte()) |byte| {
        assert(byte == '\n');
        reader.toss(1);
        check.update("\n");
    } else |err| switch (err) {
        error.EndOfStream => if (length == 0) return null,
        error.ReadFailed => return error.ReadFailed,
    }
    return out[0..length];
}

/// Reads the status line and headers, keeping the status, Location and ETag.
fn readHead(reader: *std.Io.Reader, head: *Head) Error!void {
    assert(head.status == 0);
    assert(head.location_len == 0);
    var total: u32 = 0;
    var lines: u32 = 0;
    while (lines < header_size_max) : (lines += 1) {
        const raw = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.ReadFailed => return error.ConnectionFailed,
            error.EndOfStream, error.StreamTooLong => return error.HeadInvalid,
        };
        total += @intCast(raw.len);
        if (total > header_size_max) return error.HeadInvalid;
        if (raw.len < 2 or raw[raw.len - 2] != '\r') return error.HeadInvalid;
        const line = raw[0 .. raw.len - 2];
        if (lines == 0) {
            head.status = try statusCode(line);
            continue;
        }
        if (line.len == 0) return;
        try header(line, head);
    }
    return error.HeadInvalid;
}

fn statusCode(line: []const u8) Error!u16 {
    assert(line.len < header_size_max);
    const prefix = "HTTP/1.1 ";
    if (line.len < prefix.len + 3 or !std.mem.startsWith(u8, line, prefix)) return error.HeadInvalid;
    if (line.len > prefix.len + 3 and line[prefix.len + 3] != ' ') return error.HeadInvalid;
    const code = std.fmt.parseInt(u16, line[prefix.len..][0..3], 10) catch return error.HeadInvalid;
    if (code < 100 or code > 599) return error.HeadInvalid;
    assert(code <= 599);
    return code;
}

fn header(line: []const u8, head: *Head) Error!void {
    assert(line.len > 0);
    assert(head.status != 0);
    const colon = std.mem.findScalar(u8, line, ':') orelse return error.HeadInvalid;
    const name = line[0..colon];
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
    if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
        if (std.ascii.eqlIgnoreCase(value, "chunked")) {
            head.chunked = true;
        } else if (!std.ascii.eqlIgnoreCase(value, "identity")) return error.HeadInvalid;
    } else if (std.ascii.eqlIgnoreCase(name, "location")) {
        if (value.len > head.location.len) return error.HeadInvalid;
        @memcpy(head.location[0..value.len], value);
        head.location_len = @intCast(value.len);
    } else if (std.ascii.eqlIgnoreCase(name, "etag")) {
        // An ETag too long or odd to send back is dropped: the next look reads it all.
        head.etag.set(value) catch {
            head.etag.len = 0;
        };
    }
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// Takes each batch at once, keeping the IDs, as a loop would.
const Taker = struct {
    var ids: [64]u32 = undefined;
    var count: u32 = 0;
    var batches: u32 = 0;
    var lasts: u32 = 0;

    fn reset() void {
        count = 0;
        batches = 0;
        lasts = 0;
    }

    fn take(stream: *Stream) Error!void {
        assert(stream.rows_len <= batch_rows_max);
        assert(stream.handed == stream.rows_len);
        for (stream.rows[0..stream.rows_len]) |row| {
            if (count < ids.len) ids[count] = row.id;
            count += 1;
        }
        batches += 1;
        lasts += @intFromBool(stream.last);
    }
};

fn testStream() !*Stream {
    const stream = try testing.allocator.create(Stream);
    stream.* = .{ .handoff = Taker.take };
    stream.begin(.table, .categories, 1);
    Taker.reset();
    return stream;
}

fn gzipped(out: []u8, text: []const u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(out);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compress = try std.compress.flate.Compress.init(&writer, &window, .gzip, .default);
    try compress.writer.writeAll(text);
    try compress.finish();
    return writer.buffered();
}

const ok_head = "HTTP/1.1 200 OK\r\nContent-Type: application/gzip\r\nETag: \"abc\"\r\n\r\n";

test "stream: a gzip table is split into records and handed over last once ended" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    var packed_buffer: [512]u8 = undefined;
    const body_text = "{\"_key\":1,\"name\":\"A\"}\n\n{\"_key\":2,\"name\":{\"en\":\"B\"}}\n{\"_key\":3}";
    const packed_body = try gzipped(&packed_buffer, body_text);
    var reply: [1024]u8 = undefined;
    @memcpy(reply[0..ok_head.len], ok_head);
    @memcpy(reply[ok_head.len..][0..packed_body.len], packed_body);
    var reader: std.Io.Reader = .fixed(reply[0 .. ok_head.len + packed_body.len]);
    try testing.expectEqual(@as(u32, 3), try stream.consume(&reader));
    try testing.expectEqual(@as(u16, 200), stream.head.status);
    try testing.expectEqualStrings("\"abc\"", stream.head.etag.slice());
    try testing.expectEqual(@as(u32, 3), Taker.count);
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, Taker.ids[0..3]);
    try testing.expectEqual(@as(u32, 1), Taker.lasts);
    try testing.expect(stream.seen.contains(.name));
}

test "stream: a cut gzip body never hands its last batch over" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    var packed_buffer: [512]u8 = undefined;
    const packed_body = try gzipped(&packed_buffer, "{\"_key\":1}\n{\"_key\":2}\n");
    var reply: [1024]u8 = undefined;
    @memcpy(reply[0..ok_head.len], ok_head);
    @memcpy(reply[ok_head.len..][0..packed_body.len], packed_body);
    // Cut before gzip's eight-byte trailer ends.
    var reader: std.Io.Reader = .fixed(reply[0 .. ok_head.len + packed_body.len - 3]);
    try testing.expectError(error.GzipInvalid, stream.consume(&reader));
    try testing.expectEqual(error.GzipInvalid, stream.failure.?);
    try testing.expectEqual(@as(u32, 0), Taker.lasts);
}

test "stream: a full batch is handed over before the next row" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    var text: [batch_rows_max * 16 + 64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    try writer.writeAll(ok_head);
    for (0..batch_rows_max + 1) |index_value| try writer.print("{{\"_key\":{d}}}\n", .{index_value + 1});
    var reader: std.Io.Reader = .fixed(writer.buffered());
    try testing.expectEqual(batch_rows_max + 1, try stream.consume(&reader));
    try testing.expectEqual(@as(u32, 2), Taker.batches);
    try testing.expectEqual(@as(u32, 1), Taker.lasts);
}

test "stream: a redirect keeps its Location and reads no body" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    stream.begin(.index, .types, 1);
    var reader: std.Io.Reader = .fixed("HTTP/1.1 302 Found\r\nlocation: /tranquility/3/\r\n\r\nignored");
    try testing.expectEqual(@as(u32, 0), try stream.consume(&reader));
    try testing.expectEqual(@as(u16, 302), stream.head.status);
    try testing.expectEqualStrings("/tranquility/3/", stream.head.location[0..stream.head.location_len]);
}

test "stream: an index is kept whole, plain or gzip" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    stream.begin(.index, .types, 1);
    var reader: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\n\r\n{\"release\":1}");
    try testing.expectEqual(@as(u32, 13), try stream.consume(&reader));
    try testing.expectEqualStrings("{\"release\":1}", stream.index_text[0..stream.index_len]);
}

test "stream: each bad reply gives its named error" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    const cases = [_]struct { text: []const u8, err: Error }{
        .{ .text = "HTTP/1.0 200 OK\r\n\r\n", .err = error.HeadInvalid },
        .{ .text = "HTTP/1.1 200 OK\n\n", .err = error.HeadInvalid },
        .{ .text = "HTTP/1.1 200 OK\r\nX: y\r\n", .err = error.HeadInvalid },
        .{ .text = "HTTP/1.1 200 OK\r\nbad\r\n\r\n", .err = error.HeadInvalid },
        .{ .text = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", .err = error.ChunkInvalid },
        .{ .text = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabcXY", .err = error.ChunkInvalid },
        .{ .text = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n9\r\n{\"_key\"", .err = error.ConnectionFailed },
        .{ .text = "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n", .err = error.HeadInvalid },
        .{ .text = "HTTP/1.1 200 OK\r\n\r\n{\"_key\":1}\n{\"name\":\"x\"}\n", .err = error.KeyInvalid },
        .{ .text = "HTTP/1.1 200 OK\r\n\r\n\x1f\x8bnot gzip", .err = error.GzipInvalid },
        .{ .text = "HTTP/1.1 200 OK\r\n\r\n", .err = error.TableEmpty },
        .{ .text = "HTTP/1.1 200 OK\r\n\r\n\n\n", .err = error.TableEmpty },
        // CCP's placeholder alone is no table.
        .{ .text = "HTTP/1.1 200 OK\r\n\r\n{\"_key\":0}\n", .err = error.TableEmpty },
    };
    for (cases) |case| {
        stream.begin(.table, .categories, 1);
        var reader: std.Io.Reader = .fixed(case.text);
        try testing.expectError(case.err, stream.consume(&reader));
    }
}

test "stream: CCP's placeholder, numbered zero, is dropped wherever it stands" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    const bodies = [_][]const u8{
        "{\"_key\":0,\"name\":\"#System\"}\n{\"_key\":6}\n{\"_key\":7}\n",
        "{\"_key\":6}\n{\"_key\":7}\n{\"_key\":0,\"name\":\"#System\"}\n",
    };
    for (bodies) |body| {
        stream.begin(.table, .categories, 1);
        Taker.reset();
        var text: [256]u8 = undefined;
        var reader: std.Io.Reader = .fixed(try std.fmt.bufPrint(&text, ok_head ++ "{s}", .{body}));
        try testing.expectEqual(@as(u32, 2), try stream.consume(&reader));
        try testing.expectEqualSlices(u32, &.{ 6, 7 }, Taker.ids[0..Taker.count]);
    }
}

test "stream: a line at the bound is read and one past it refused" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    const text = try testing.allocator.alloc(u8, ok_head.len + line_size_max + 2);
    defer testing.allocator.free(text);
    @memcpy(text[0..ok_head.len], ok_head);
    const line = text[ok_head.len..];
    const start = "{\"_key\":1,\"x\":\"";
    @memcpy(line[0..start.len], start);
    @memset(line[start.len .. line_size_max - 2], 'a');
    @memcpy(line[line_size_max - 2 ..][0..3], "\"}\n");
    var reader: std.Io.Reader = .fixed(text[0 .. ok_head.len + line_size_max + 1]);
    try testing.expectEqual(@as(u32, 1), try stream.consume(&reader));
    stream.begin(.table, .categories, 1);
    @memcpy(line[line_size_max - 2 ..][0..4], "a\"}\n");
    reader = .fixed(text[0 .. ok_head.len + line_size_max + 2]);
    try testing.expectError(error.LineTooLong, stream.consume(&reader));
}

test "stream: a cancelled stream stops at its next batch" {
    const stream = try testing.allocator.create(Stream);
    defer testing.allocator.destroy(stream);
    stream.* = .{};
    stream.begin(.table, .categories, nowNs());
    stream.cancel();
    var reader: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\n\r\n{\"_key\":1}\n");
    try testing.expectError(error.Cancelled, stream.consume(&reader));
}

test "stream: a body whose gzip check fails is refused, though it inflates" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    var packed_buffer: [512]u8 = undefined;
    const packed_body = try gzipped(&packed_buffer, "{\"_key\":1}\n{\"_key\":2}\n");
    var reply: [1024]u8 = undefined;
    @memcpy(reply[0..ok_head.len], ok_head);
    @memcpy(reply[ok_head.len..][0..packed_body.len], packed_body);
    const length = ok_head.len + packed_body.len;
    // The CRC-32, the trailer's first four bytes, changed.
    reply[length - 8] ^= 1;
    var reader: std.Io.Reader = .fixed(reply[0..length]);
    try testing.expectError(error.GzipInvalid, stream.consume(&reader));
    try testing.expectEqual(@as(u32, 0), Taker.lasts);
    // The length, the last four, changed.
    reply[length - 8] ^= 1;
    reply[length - 1] ^= 1;
    stream.begin(.table, .categories, 1);
    reader = .fixed(reply[0..length]);
    try testing.expectError(error.GzipInvalid, stream.consume(&reader));
    reply[length - 1] ^= 1;
    stream.begin(.table, .categories, 1);
    reader = .fixed(reply[0..length]);
    try testing.expectEqual(@as(u32, 2), try stream.consume(&reader));
}

test "stream: a chunked body reads as a plain one, gzip or not" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    var reader: std.Io.Reader = .fixed(head ++ "b;x=1\r\n{\"_key\":1}\n\r\n" ++ "5\r\n{\"_ke\r\n5\r\ny\":2}\r\n0\r\nX-T: 1\r\n\r\n");
    try testing.expectEqual(@as(u32, 2), try stream.consume(&reader));
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, Taker.ids[0..2]);
    var packed_buffer: [512]u8 = undefined;
    const packed_body = try gzipped(&packed_buffer, "{\"_key\":3}\n");
    var reply: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&reply);
    try writer.print("{s}{x}\r\n", .{ head, packed_body.len - 4 });
    try writer.writeAll(packed_body[0 .. packed_body.len - 4]);
    try writer.print("\r\n4\r\n{s}\r\n0\r\n\r\n", .{packed_body[packed_body.len - 4 ..]});
    stream.begin(.table, .categories, 1);
    Taker.reset();
    reader = .fixed(writer.buffered());
    try testing.expectEqual(@as(u32, 1), try stream.consume(&reader));
    try testing.expectEqual(@as(u32, 3), Taker.ids[0]);
}

test "stream: anything after the gzip member is refused, not taken as the end" {
    const stream = try testStream();
    defer testing.allocator.destroy(stream);
    var packed_buffer: [512]u8 = undefined;
    const packed_body = try gzipped(&packed_buffer, "{\"_key\":1}\n");
    var reply: [1024]u8 = undefined;
    @memcpy(reply[0..ok_head.len], ok_head);
    @memcpy(reply[ok_head.len..][0..packed_body.len], packed_body);
    @memcpy(reply[ok_head.len + packed_body.len ..][0..packed_body.len], packed_body);
    var reader: std.Io.Reader = .fixed(reply[0 .. ok_head.len + 2 * packed_body.len]);
    try testing.expectError(error.GzipInvalid, stream.consume(&reader));
    try testing.expectEqual(@as(u32, 0), Taker.lasts);
}

test "stream: a worker that stops waiting gives its batch back" {
    const stream = try testing.allocator.create(Stream);
    defer testing.allocator.destroy(stream);
    stream.init();
    stream.begin(.table, .categories, 1);
    stream.deadline_ns = 1;
    // The deadline has passed: the wait ends at once, and the batch isn't left full.
    var reader: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\n\r\n{\"_key\":1}\n");
    try testing.expectError(error.Timeout, stream.consume(&reader));
    try testing.expectEqual(State.filling, stream.state.load(.acquire));
    try testing.expectEqual(@as(?[]const records.Row, null), stream.batch());
    stream.begin(.table, .categories, 2);
}
