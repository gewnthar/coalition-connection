//! Test only: backend messages built up by hand and handed to a driver exchange one at a
//! time, for the token module's jobs.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const wire = @import("../pg/wire.zig");
const driver = @import("../pg/driver.zig");
const seal = @import("seal.zig");

comptime {
    assert(builtin.is_test);
}

const Receive = *const fn (context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step;

/// Backend messages for a test, built up and handed to the job one at a time.
pub const Backend = struct {
    buffer: [8192]u8 = undefined,
    length: u32 = 0,

    pub fn message(self: *Backend, kind: u8, body: []const u8) void {
        assert(self.length + 5 + body.len <= self.buffer.len);
        self.buffer[self.length] = kind;
        std.mem.writeInt(i32, self.buffer[self.length + 1 ..][0..4], @intCast(body.len + 4), .big);
        @memcpy(self.buffer[self.length + 5 ..][0..body.len], body);
        self.length += @intCast(5 + body.len);
    }

    /// ParseComplete, BindComplete and a RowDescription of `oids`, all binary.
    pub fn head(self: *Backend, comptime oids: []const i32) void {
        var body: [2 + 16 * 19]u8 = undefined;
        assert(oids.len <= 16);
        var at: u32 = 2;
        std.mem.writeInt(i16, body[0..2], @intCast(oids.len), .big);
        for (oids) |oid| {
            const column = "c\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00";
            @memcpy(body[at..][0..column.len], column);
            at += column.len;
            std.mem.writeInt(i32, body[at..][0..4], oid, .big);
            @memcpy(body[at + 4 ..][0..8], "\xff\xff" ++ "\xff\xff\xff\xff" ++ "\x00\x01");
            at += 12;
        }
        self.message('1', "");
        self.message('2', "");
        self.message('T', body[0..at]);
    }

    pub fn end(self: *Backend, tag: []const u8) void {
        self.message('C', tag);
        self.message('Z', "I");
    }

    pub fn keyRow(self: *Backend, id: i16) void {
        var body: [2 + 4 + 2]u8 = undefined;
        std.mem.writeInt(i16, body[0..2], 1, .big);
        std.mem.writeInt(i32, body[2..6], 2, .big);
        std.mem.writeInt(i16, body[6..8], id, .big);
        self.message('D', &body);
    }

    /// A `Checks` row holding `sealed`, in the statement's column order: version, key ID,
    /// nonce, tag, ciphertext.
    pub fn checkRow(self: *Backend, sealed: *const seal.Sealed) void {
        self.sealedRow(null, sealed);
    }

    /// A `SweepBatch` row: `character_id`'s token, holding `sealed`.
    pub fn tokenRow(self: *Backend, character_id: i64, sealed: *const seal.Sealed) void {
        self.sealedRow(character_id, sealed);
    }

    /// A row of one int8, as `Reseal` returns.
    pub fn idRow(self: *Backend, id: i64) void {
        var body: [2 + 4 + 8]u8 = undefined;
        std.mem.writeInt(i16, body[0..2], 1, .big);
        std.mem.writeInt(i32, body[2..6], 8, .big);
        std.mem.writeInt(i64, body[6..14], id, .big);
        self.message('D', &body);
    }

    fn sealedRow(self: *Backend, character_id: ?i64, sealed: *const seal.Sealed) void {
        assert(sealed.len > 0);
        var body: [2 + 4 * 6 + 8 + 2 + 2 + 24 + 16 + seal.token_size_max]u8 = undefined;
        var at: u32 = 2;
        var id_bytes: [8]u8 = undefined;
        const version: [2]u8 = .{ 0, sealed.version };
        const key: [2]u8 = .{ 0, sealed.key_id };
        const all = [_][]const u8{ &id_bytes, &version, &key, &sealed.nonce, &sealed.tag, sealed.ciphertextSlice() };
        const values = if (character_id) |id| blk: {
            std.mem.writeInt(i64, &id_bytes, id, .big);
            break :blk all[0..];
        } else all[1..];
        std.mem.writeInt(i16, body[0..2], @intCast(values.len), .big);
        for (values) |value| {
            std.mem.writeInt(i32, body[at..][0..4], @intCast(value.len), .big);
            @memcpy(body[at + 4 ..][0..value.len], value);
            at += @intCast(4 + value.len);
        }
        assert(at <= body.len);
        self.message('D', body[0..at]);
    }

    /// Hands every message to the exchange's `receive`, in order, and returns the last
    /// step, or the error that ended it.
    pub fn feed(self: *const Backend, context: *anyopaque, receive: Receive, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        assert(self.length > 0);
        var position: u32 = 0;
        var step: driver.Exchange.Step = .pending;
        while (position < self.length) {
            const frame = wire.decodeFrame(self.buffer[position..self.length]) catch unreachable;
            position += @intCast(frame.consumed);
            step = try receive(context, frame, writer);
        }
        assert(position == self.length);
        return step;
    }
};
