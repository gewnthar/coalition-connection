//! Postgres startup and authentication (roadmap core 10).
//!
//! Job:
//!   Log in to Postgres: send the startup message, authenticate with SCRAM-SHA-256 and
//!   nothing weaker, then read the server's settings up to its first ReadyForQuery. The
//!   type does no I/O: the event loop sends what `begin` and `receive` write, and hands
//!   `receive` each backend message `wire.decodeFrame` splits off what it reads, so a
//!   login never waits on I/O. Its one stall is the SCRAM key derivation, bounded by
//!   postgres_scram_iterations_max.
//!
//! Inputs:
//!   The user, database and password from the config; a client nonce made from random
//!   bytes at the I/O boundary; then backend messages, one at a time.
//!
//! Outputs:
//!   Frontend messages written to the caller's `wire.Writer`; `.ready` once the server is
//!   ready for queries, with its backend key kept for cancel requests; or a named error.
//!   Any error ends the login: the caller closes the connection.
//!
//! Refused: every method but SCRAM-SHA-256 (trust, cleartext and MD5 passwords, Kerberos,
//! GSSAPI and SSPI), and an AuthenticationOk before the server has proved it knows the
//! password's verifier, since that would let anything on the socket pose as Postgres.
//! SCRAM-SHA-256-PLUS is never chosen: there is no TLS channel to bind to.
//!
//! Limits (src/constants.zig):
//!   postgres_credential_size_max, and those of wire.zig and scram.zig.

const std = @import("std");
const assert = std.debug.assert;
const wire = @import("wire.zig");
const scram = @import("scram.zig");

/// The most mechanisms a server's SASL list may name before it is refused.
pub const mechanisms_max: u32 = 8;

/// Postgres's authentication request codes.
const Request = enum(i32) {
    ok = 0,
    kerberos_v5 = 2,
    cleartext_password = 3,
    md5_password = 5,
    gss = 7,
    gss_continue = 8,
    sspi = 9,
    sasl = 10,
    sasl_continue = 11,
    sasl_final = 12,
    _,
};

pub const Options = struct {
    user: []const u8,
    database: []const u8,
    password: []const u8,
};

pub const Error = scram.Error || wire.BodyError || wire.EncodeError || error{
    /// A user or database name empty or too long, or a password scram.zig can't send.
    OptionsInvalid,
    /// The server asked for a method other than SCRAM-SHA-256.
    AuthenticationMethodRefused,
    /// The server's SASL list doesn't hold SCRAM-SHA-256, or holds too many names.
    MechanismMissing,
    /// AuthenticationOk before SCRAM finished: the server skipped authentication.
    AuthenticationSkipped,
    /// The server sent an ErrorResponse; it closes the connection after one at startup.
    ServerError,
    /// The server can't speak protocol 3.0 as asked (NegotiateProtocolVersion).
    ProtocolRefused,
    /// A message that has no place at this point of the login.
    UnexpectedMessage,
};

pub const Step = enum { pending, ready };

pub const State = enum { initial, awaiting_method, awaiting_continue, awaiting_final, awaiting_ok, awaiting_ready, ready };

/// The process ID and secret key a cancel request names.
pub const BackendKey = struct { process_id: i32, secret_key: i32 };

pub const Startup = struct {
    options: Options,
    scram: scram.Client,
    state: State = .initial,
    backend_key: ?BackendKey = null,

    pub fn init(options: Options, nonce: []const u8) Error!Startup {
        const max = scram.credential_size_max;
        if (options.user.len == 0 or options.user.len > max) return error.OptionsInvalid;
        if (options.database.len == 0 or options.database.len > max) return error.OptionsInvalid;
        if (!scram.passwordSupported(options.password)) return error.OptionsInvalid;
        const startup: Startup = .{ .options = options, .scram = try .init(nonce) };
        assert(startup.options.user.len <= max);
        assert(startup.options.database.len <= max);
        return startup;
    }

    /// Writes the startup message: protocol 3.0, the user and the database.
    pub fn begin(self: *Startup, writer: *wire.Writer) Error!void {
        assert(self.state == .initial);
        const before = writer.written().len;
        try writer.startup(&.{
            .{ .name = "user", .value = self.options.user },
            .{ .name = "database", .value = self.options.database },
        });
        self.state = .awaiting_method;
        assert(writer.written().len > before);
    }

    /// Takes one backend message. Whatever must be sent back is written to `writer`.
    pub fn receive(self: *Startup, frame: wire.Frame, writer: *wire.Writer) Error!Step {
        assert(self.state != .initial);
        assert(self.state != .ready);
        switch (frame.kind) {
            .error_response => return error.ServerError,
            .negotiate_protocol_version => return error.ProtocolRefused,
            // A notice may come at any time and changes nothing.
            .notice_response => return .pending,
            .authentication => try self.authentication(frame.body, writer),
            .parameter_status => try self.parameterStatus(frame.body),
            .backend_key_data => try self.backendKey(frame.body),
            .ready_for_query => {
                if (self.state != .awaiting_ready) return error.UnexpectedMessage;
                self.state = .ready;
                assert(self.scram.state == .done);
                return .ready;
            },
            else => return error.UnexpectedMessage,
        }
        assert(self.state != .ready);
        return .pending;
    }

    fn authentication(self: *Startup, body: []const u8, writer: *wire.Writer) Error!void {
        assert(body.len >= 4);
        var reader: wire.Reader = .init(body);
        const request: Request = @fromBackingInt(@intCast(try reader.int32()));
        switch (request) {
            .sasl => {
                if (self.state != .awaiting_method) return error.UnexpectedMessage;
                try chooseMechanism(&reader);
                const first = try self.scram.clientFirst("");
                try writeSaslInitial(writer, first);
                self.state = .awaiting_continue;
            },
            .sasl_continue => {
                if (self.state != .awaiting_continue) return error.UnexpectedMessage;
                const challenge = try reader.bytes(reader.remaining());
                const final = try self.scram.clientFinal(self.options.password, challenge);
                try writer.begin(.password);
                try writer.bytes(final);
                writer.finish();
                self.state = .awaiting_final;
            },
            .sasl_final => {
                if (self.state != .awaiting_final) return error.UnexpectedMessage;
                try self.scram.verifyServerFinal(try reader.bytes(reader.remaining()));
                self.state = .awaiting_ok;
            },
            .ok => {
                if (self.state != .awaiting_ok) return error.AuthenticationSkipped;
                try reader.finish();
                self.state = .awaiting_ready;
            },
            else => return error.AuthenticationMethodRefused,
        }
        assert(self.state != .awaiting_method);
    }

    fn parameterStatus(self: *Startup, body: []const u8) Error!void {
        if (self.state != .awaiting_ready) return error.UnexpectedMessage;
        var reader: wire.Reader = .init(body);
        // The settings are read by the slices that need them; here they are only checked
        // for shape.
        const name = try reader.string();
        _ = try reader.string();
        try reader.finish();
        assert(reader.position == body.len);
        assert(reader.position > name.len);
    }

    fn backendKey(self: *Startup, body: []const u8) Error!void {
        if (self.state != .awaiting_ready) return error.UnexpectedMessage;
        if (self.backend_key != null) return error.UnexpectedMessage;
        var reader: wire.Reader = .init(body);
        const key: BackendKey = .{ .process_id = try reader.int32(), .secret_key = try reader.int32() };
        try reader.finish();
        assert(reader.position == 8);
        assert(self.scram.state == .done);
        self.backend_key = key;
    }
};

/// Reads the SASL list, a run of names ended by an empty one; SCRAM-SHA-256 must be among
/// them.
fn chooseMechanism(reader: *wire.Reader) Error!void {
    assert(reader.position == 4);
    var found = false;
    for (0..mechanisms_max + 1) |_| {
        const name = try reader.string();
        if (name.len == 0) {
            try reader.finish();
            if (!found) return error.MechanismMissing;
            return;
        }
        if (std.mem.eql(u8, name, scram.mechanism)) found = true;
    }
    // A list longer than mechanisms_max names: something is left after the last one read.
    assert(reader.remaining() > 0 or reader.position == reader.body.len);
    return error.MechanismMissing;
}

/// SASLInitialResponse: the mechanism's name, then the client-first message's length and
/// bytes.
fn writeSaslInitial(writer: *wire.Writer, first: []const u8) Error!void {
    assert(first.len > 0);
    assert(first.len <= scram.message_size_max);
    try writer.begin(.password);
    try writer.string(scram.mechanism);
    try writer.int32(@intCast(first.len));
    try writer.bytes(first);
    writer.finish();
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

// RFC 7677's nonce, salt and password, with the user name empty as Postgres sends it. The
// client-final and server-final below were computed apart from this code (Python's hashlib
// and hmac), since RFC 7677's own vectors name the user "user".
const test_nonce = "rOprNGfwEbeRWgbNEkqO";
const server_first = "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0," ++
    "s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096";
const client_final = "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0," ++
    "p=qvT2SWdEH5Q06albL+hjSYuUhCG7VndFyzIb7CK4n9k=";
const server_final = "v=3HO6Qt1M4MKJrmlKaoOqLAI0/0TV0HZe7J9H3MBtSOg=";
const test_options: Options = .{ .user = "app", .database = "coalition", .password = "pencil" };

/// One backend message, framed: type byte, length word, body. Call it at comptime.
fn backend(comptime kind: wire.Backend, comptime body: []const u8) [5 + body.len]u8 {
    var length: [4]u8 = undefined;
    std.mem.writeInt(i32, &length, body.len + 4, .big);
    const framed = [_]u8{@backingInt(kind)} ++ length ++ body[0..body.len].*;
    assert(std.mem.readInt(i32, framed[1..5], .big) == framed.len - 1);
    assert(framed[0] == @backingInt(kind));
    return framed;
}

/// An Authentication message: the request code, then the rest of its body.
fn auth(comptime code: i32, comptime rest: []const u8) [9 + rest.len]u8 {
    var word: [4]u8 = undefined;
    std.mem.writeInt(i32, &word, code, .big);
    const framed = backend(.authentication, &(word ++ rest[0..rest.len].*));
    assert(std.mem.readInt(i32, framed[5..9], .big) == code);
    assert(framed[0] == 'R');
    return framed;
}

const sasl_offer = &auth(10, scram.mechanism ++ "\x00\x00");
const ok = &auth(0, "");
const ready = &backend(.ready_for_query, "I");

const Harness = struct {
    startup: Startup,
    buffer: [1024]u8 = undefined,
    writer: wire.Writer = undefined,

    /// Hands the login one framed message; `writer` then holds only what it wrote back.
    fn feed(harness: *Harness, bytes: []const u8) Error!Step {
        harness.writer = .init(&harness.buffer);
        const frame = wire.decodeFrame(bytes) catch unreachable; // Tests frame their own.
        assert(frame.consumed == bytes.len);
        return harness.startup.receive(frame, &harness.writer);
    }
};

/// A login that has sent its startup message and then taken `messages`.
fn loginAfter(messages: []const []const u8) !Harness {
    var harness: Harness = .{ .startup = try .init(test_options, test_nonce) };
    harness.writer = .init(&harness.buffer);
    try harness.startup.begin(&harness.writer);
    for (messages) |message| try testing.expectEqual(Step.pending, try harness.feed(message));
    return harness;
}

const through_final = [_][]const u8{ sasl_offer, &auth(11, server_first), &auth(12, server_final) };
const through_ok = through_final ++ [_][]const u8{ok};

test "startup: writes the startup message" {
    var harness = try loginAfter(&.{});
    const expected = "\x00\x00\x00\x25\x00\x03\x00\x00user\x00app\x00database\x00coalition\x00\x00";
    try testing.expectEqualStrings(expected, harness.writer.written());
    try testing.expectEqual(State.awaiting_method, harness.startup.state);
}

test "startup: a whole login, each SCRAM message framed as Postgres expects" {
    var harness = try loginAfter(&.{});
    const offer = &comptime auth(10, "SCRAM-SHA-256-PLUS\x00" ++ scram.mechanism ++ "\x00\x00");
    try testing.expectEqual(Step.pending, try harness.feed(offer));
    const first = "n,,n=,r=" ++ test_nonce;
    try testing.expectEqualStrings("p\x00\x00\x00\x32" ++ scram.mechanism ++ "\x00" ++
        "\x00\x00\x00\x1c" ++ first, harness.writer.written());
    try testing.expectEqual(Step.pending, try harness.feed(&comptime auth(11, server_first)));
    try testing.expectEqualStrings("p\x00\x00\x00\x6e" ++ client_final, harness.writer.written());
    try testing.expectEqual(Step.pending, try harness.feed(&comptime auth(12, server_final)));
    try testing.expectEqual(Step.pending, try harness.feed(ok));
    try testing.expectEqual(Step.pending, try harness.feed(&comptime backend(.parameter_status, "server_version\x0018.1\x00")));
    try testing.expectEqual(Step.pending, try harness.feed(&comptime backend(.backend_key_data, "\x00\x00\x01\x02\x00\x00\x00\x07")));
    try testing.expectEqual(Step.pending, try harness.feed(&comptime backend(.notice_response, "\x00")));
    try testing.expectEqual(Step.ready, try harness.feed(ready));
    try testing.expectEqual(@as(usize, 0), harness.writer.written().len);
    try testing.expectEqual(BackendKey{ .process_id = 258, .secret_key = 7 }, harness.startup.backend_key.?);
}

test "startup: every method weaker than SCRAM-SHA-256 is refused" {
    // Kerberos, cleartext, MD5 (with its salt), GSSAPI, SSPI, and a code Postgres never sends.
    const refused = [_][]const u8{ &comptime auth(2, ""), &comptime auth(3, ""), &comptime auth(5, "salt"), &comptime auth(7, ""), &comptime auth(9, ""), &comptime auth(99, "") };
    for (refused) |message| {
        var harness = try loginAfter(&.{});
        try testing.expectError(error.AuthenticationMethodRefused, harness.feed(message));
        try testing.expectEqual(@as(usize, 0), harness.writer.written().len);
    }
    var plus_only = try loginAfter(&.{});
    try testing.expectError(error.MechanismMissing, plus_only.feed(&comptime auth(10, "SCRAM-SHA-256-PLUS\x00\x00")));
    var empty = try loginAfter(&.{});
    try testing.expectError(error.MechanismMissing, empty.feed(&comptime auth(10, "\x00")));
    var long = try loginAfter(&.{});
    const nine = "a\x00b\x00c\x00d\x00e\x00f\x00g\x00h\x00" ++ scram.mechanism ++ "\x00\x00";
    try testing.expectError(error.MechanismMissing, long.feed(&comptime auth(10, nine)));
    var unterminated = try loginAfter(&.{});
    try testing.expectError(error.StringUnterminated, unterminated.feed(&comptime auth(10, scram.mechanism)));
}

test "startup: AuthenticationOk before SCRAM finishes is refused at every step" {
    const steps = [_][]const []const u8{ &.{}, through_final[0..1], through_final[0..2] };
    for (steps) |before| {
        var harness = try loginAfter(before);
        try testing.expectError(error.AuthenticationSkipped, harness.feed(ok));
    }
    // And a second one after the first.
    var twice = try loginAfter(&through_ok);
    try testing.expectError(error.AuthenticationSkipped, twice.feed(ok));
}

test "startup: a server that can't prove the verifier is refused before AuthenticationOk" {
    var harness = try loginAfter(through_final[0..2]);
    try testing.expectError(error.ServerSignatureInvalid, harness.feed(&comptime auth(12, "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")));
    try testing.expectEqual(State.awaiting_final, harness.startup.state);
}

test "startup: messages out of place are refused" {
    var early_ready = try loginAfter(&.{});
    try testing.expectError(error.UnexpectedMessage, early_ready.feed(ready));
    var early_parameter = try loginAfter(through_final[0..1]);
    try testing.expectError(error.UnexpectedMessage, early_parameter.feed(&comptime backend(.parameter_status, "a\x00b\x00")));
    var early_key = try loginAfter(&.{});
    try testing.expectError(error.UnexpectedMessage, early_key.feed(&comptime backend(.backend_key_data, "\x00\x00\x00\x00\x00\x00\x00\x00")));
    var second_key = try loginAfter(&through_ok);
    _ = try second_key.feed(&comptime backend(.backend_key_data, "\x00\x00\x00\x00\x00\x00\x00\x00"));
    try testing.expectError(error.UnexpectedMessage, second_key.feed(&comptime backend(.backend_key_data, "\x00\x00\x00\x00\x00\x00\x00\x00")));
    var repeated_offer = try loginAfter(through_final[0..1]);
    try testing.expectError(error.UnexpectedMessage, repeated_offer.feed(sasl_offer));
    var early_continue = try loginAfter(&.{});
    try testing.expectError(error.UnexpectedMessage, early_continue.feed(&comptime auth(11, server_first)));
    var early_final = try loginAfter(through_final[0..1]);
    try testing.expectError(error.UnexpectedMessage, early_final.feed(&comptime auth(12, server_final)));
    var query_reply = try loginAfter(&through_ok);
    try testing.expectError(error.UnexpectedMessage, query_reply.feed(&comptime backend(.command_complete, "x\x00")));
}

test "startup: server errors and protocol refusals end the login" {
    var error_reply = try loginAfter(through_final[0..2]);
    try testing.expectError(error.ServerError, error_reply.feed(&comptime backend(.error_response, "SFATAL\x00\x00")));
    var negotiate = try loginAfter(&.{});
    const versions = &comptime backend(.negotiate_protocol_version, "\x00\x00\x00\x00\x00\x00\x00\x00");
    try testing.expectError(error.ProtocolRefused, negotiate.feed(versions));
    var trailing_ok = try loginAfter(&through_final);
    try testing.expectError(error.BodyTrailing, trailing_ok.feed(&comptime auth(0, "x")));
    var bad_parameter = try loginAfter(&through_ok);
    try testing.expectError(error.BodyTrailing, bad_parameter.feed(&comptime backend(.parameter_status, "a\x00b\x00c")));
}

test "startup: options are checked before anything is sent" {
    const long_bytes: [scram.credential_size_max + 1]u8 = @splat('a');
    const long: []const u8 = &long_bytes;
    try testing.expectError(error.OptionsInvalid, Startup.init(.{ .user = "", .database = "d", .password = "p" }, test_nonce));
    try testing.expectError(error.OptionsInvalid, Startup.init(.{ .user = "u", .database = "", .password = "p" }, test_nonce));
    try testing.expectError(error.OptionsInvalid, Startup.init(.{ .user = "u", .database = "d", .password = "" }, test_nonce));
    try testing.expectError(error.OptionsInvalid, Startup.init(.{ .user = long, .database = "d", .password = "p" }, test_nonce));
    try testing.expectError(error.OptionsInvalid, Startup.init(.{ .user = "u", .database = long, .password = "p" }, test_nonce));
    try testing.expectError(error.OptionsInvalid, Startup.init(.{ .user = "u", .database = "d", .password = long }, test_nonce));
    try testing.expectError(error.NonceInvalid, Startup.init(test_options, "a,b"));
}

test "startup: the password's characters are checked before anything is sent" {
    const bad = [_][]const u8{ "p\xc3\xa9", "p\tq", "p\x7f" };
    for (bad) |password| {
        const options: Options = .{ .user = "u", .database = "d", .password = password };
        try testing.expectError(error.OptionsInvalid, Startup.init(options, test_nonce));
    }
}

test "startup: a server-final error ends the login before AuthenticationOk" {
    var harness = try loginAfter(through_final[0..2]);
    try testing.expectError(error.ServerRejected, harness.feed(&comptime auth(12, "e=invalid-proof")));
    try testing.expectEqual(State.awaiting_final, harness.startup.state);
}

test "startup: settings and the backend key are refused between SASLFinal and AuthenticationOk" {
    var parameter = try loginAfter(&through_final);
    const status = comptime backend(.parameter_status, "a\x00b\x00");
    try testing.expectError(error.UnexpectedMessage, parameter.feed(&status));
    var key = try loginAfter(&through_final);
    const key_data = comptime backend(.backend_key_data, "\x00\x00\x00\x00\x00\x00\x00\x00");
    try testing.expectError(error.UnexpectedMessage, key.feed(&key_data));
    try testing.expectEqual(State.awaiting_ok, key.startup.state);
}
