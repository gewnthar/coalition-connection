//! SCRAM-SHA-256 (RFC 5802 and RFC 7677), the client side, as Postgres runs it (roadmap
//! core 10).
//!
//! Job:
//!   Build the client's two messages and check the server's two, so the app proves it
//!   knows the password without sending it, and the server proves it knows the password's
//!   verifier before the app trusts it. Channel binding is not offered ("n,,"): the app
//!   reaches Postgres on the pod's own network, with no TLS between them.
//!
//! Inputs:
//!   The client nonce (printable text, made from random bytes by `nonceFromRandom`); the
//!   user name (Postgres sends it empty, since the startup message already names the
//!   user); the password; then the server-first and server-final messages.
//!
//! Outputs:
//!   The client-first and client-final messages as slices of the client's own buffer, valid
//!   until the next call; or a named error. Every way a server message can be wrong is a
//!   named error, never a crash. The server's signature is compared in constant time.
//!
//! The password must be printable ASCII, which SASLprep leaves as it is; anything else is
//! refused rather than normalized. The user name may not hold ',' or '=', so it needs no
//! escaping. The salt, the iteration count and the server's nonce are bounded before any
//! work is done with them, and the server's nonce must extend the client's.
//!
//! Limits (src/constants.zig):
//!   postgres_credential_size_max, postgres_scram_iterations_max,
//!   postgres_scram_salt_size_max, postgres_scram_message_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.standard;

/// The mechanism's name as the server lists it.
pub const mechanism = "SCRAM-SHA-256";

pub const credential_size_max = constants.postgres_credential_size_max;
pub const iterations_max = constants.postgres_scram_iterations_max;
pub const salt_size_max = constants.postgres_scram_salt_size_max;
pub const message_size_max = constants.postgres_scram_message_size_max;

/// The fewest iterations accepted: RFC 7677 asks for at least 4096.
pub const iterations_min: u32 = 4096;

/// Random bytes behind a client nonce, and the nonce's length as base64 text.
pub const nonce_random_size: u32 = 18;
pub const nonce_text_size: u32 = base64.Encoder.calcSize(nonce_random_size);

/// The longest client nonce `init` takes, and the longest nonce the server may answer with.
pub const client_nonce_size_max: u32 = 64;
pub const server_nonce_size_max: u32 = 128;

/// No channel binding: the GS2 header, and its base64 as client-final carries it.
const gs2_header = "n,,";
const channel_binding = "biws";

const key_size: u32 = Sha256.digest_length;
const proof_text_size: u32 = base64.Encoder.calcSize(key_size);

comptime {
    // client-first: the GS2 header, "n=", the user, ",r=" and the nonce.
    assert(gs2_header.len + 2 + credential_size_max + 3 + client_nonce_size_max <= message_size_max);
    // client-final: "c=biws,r=", the server's nonce, ",p=" and the proof.
    assert(9 + server_nonce_size_max + 3 + proof_text_size <= message_size_max);
    assert(nonce_text_size <= client_nonce_size_max);
    assert(client_nonce_size_max < server_nonce_size_max);
    assert(iterations_min <= iterations_max);
}

pub const Error = error{
    /// A client nonce that is empty, too long, or holds a byte outside printable ASCII or a
    /// comma.
    NonceInvalid,
    /// A user name too long or holding ',', '=' or a byte outside printable ASCII.
    UserInvalid,
    /// A password empty, too long, or holding a byte outside printable ASCII.
    PasswordUnsupported,
    /// A server message too long, or not shaped as RFC 5802 says.
    MessageInvalid,
    /// The server asked for a mandatory extension ("m="), which no client understands.
    ExtensionRefused,
    /// The server's nonce doesn't start with the client's, adds nothing, or is too long.
    NonceMismatch,
    /// A salt that is empty, too long or not base64.
    SaltInvalid,
    /// An iteration count that isn't a plain decimal number from iterations_min to
    /// iterations_max.
    IterationsInvalid,
    /// The server-final message carried an error ("e=").
    ServerRejected,
    /// The server's signature is not the one the password gives: it doesn't know the
    /// verifier, so it is not the server the app meant to reach.
    ServerSignatureInvalid,
};

/// Encodes random bytes as a client nonce: standard base64 has no comma.
pub fn nonceFromRandom(random: *const [nonce_random_size]u8) [nonce_text_size]u8 {
    var text: [nonce_text_size]u8 = undefined;
    const encoded = base64.Encoder.encode(&text, random);
    assert(encoded.len == nonce_text_size);
    assert(std.mem.findScalar(u8, &text, ',') == null);
    return text;
}

/// True when every byte is printable ASCII, from '!' to '~', and not `excluded`.
fn printable(text: []const u8, excluded: []const u8) bool {
    assert(text.len <= message_size_max);
    assert(excluded.len <= 2);
    for (text) |byte| {
        if (byte < '!' or byte > '~') return false;
        if (std.mem.findScalar(u8, excluded, byte) != null) return false;
    }
    return true;
}

pub const State = enum { initial, first_sent, final_sent, done };

pub const Client = struct {
    state: State = .initial,
    nonce: [client_nonce_size_max]u8 = undefined,
    nonce_length: u32,
    /// client-first-message-bare, kept for the signatures.
    first_bare: [message_size_max]u8 = undefined,
    first_bare_length: u32 = 0,
    /// What the server must send in server-final.
    server_signature: [key_size]u8 = undefined,
    /// The client's outgoing message.
    out: [message_size_max]u8 = undefined,

    pub fn init(nonce: []const u8) Error!Client {
        if (nonce.len == 0 or nonce.len > client_nonce_size_max) return error.NonceInvalid;
        if (!printable(nonce, ",")) return error.NonceInvalid;
        var client: Client = .{ .nonce_length = @intCast(nonce.len) };
        @memcpy(client.nonce[0..nonce.len], nonce);
        assert(client.state == .initial);
        assert(std.mem.eql(u8, client.nonceText(), nonce));
        return client;
    }

    fn nonceText(self: *const Client) []const u8 {
        assert(self.nonce_length > 0);
        assert(self.nonce_length <= client_nonce_size_max);
        return self.nonce[0..self.nonce_length];
    }

    /// The client-first message: "n,,n=<user>,r=<nonce>".
    pub fn clientFirst(self: *Client, user: []const u8) Error![]const u8 {
        assert(self.state == .initial);
        if (user.len > credential_size_max) return error.UserInvalid;
        if (!printable(user, ",=")) return error.UserInvalid;
        comptime assert("n=".len + credential_size_max + ",r=".len + nonce_text_size <= self.first_bare.len);
        const bare = std.fmt.bufPrint(&self.first_bare, "n={s},r={s}", .{
            user, self.nonceText(),
        }) catch unreachable;
        self.first_bare_length = @intCast(bare.len);
        comptime assert(gs2_header.len + "n=".len + credential_size_max + ",r=".len + nonce_text_size <= self.out.len);
        const message = std.fmt.bufPrint(&self.out, gs2_header ++ "{s}", .{bare}) catch unreachable;
        self.state = .first_sent;
        assert(std.mem.endsWith(u8, message, self.nonceText()));
        return message;
    }

    /// Checks the server-first message, derives the keys, and returns client-final.
    pub fn clientFinal(self: *Client, password: []const u8, server_first: []const u8) Error![]const u8 {
        assert(self.state == .first_sent);
        if (!passwordSupported(password)) return error.PasswordUnsupported;
        const challenge = try parseServerFirst(server_first, self.nonceText());
        var salt: [salt_size_max]u8 = undefined;
        const salt_size = decodeSalt(&salt, challenge.salt) catch return error.SaltInvalid;
        var salted: [key_size]u8 = undefined;
        // The salted password logs in as the app: wipe it however this returns.
        defer std.crypto.secureZero(u8, &salted);
        std.crypto.pwhash.pbkdf2(&salted, password, salt[0..salt_size], challenge.iterations, HmacSha256) catch
            return error.IterationsInvalid;
        comptime assert("c=".len + channel_binding.len + ",r=".len + server_nonce_size_max <= self.out.len);
        assert(challenge.nonce.len <= server_nonce_size_max);
        const without_proof = std.fmt.bufPrint(&self.out, "c=" ++ channel_binding ++ ",r={s}", .{
            challenge.nonce,
        }) catch unreachable;
        var keys = deriveKeys(&salted, .{ self.first_bare[0..self.first_bare_length], server_first, without_proof });
        defer std.crypto.secureZero(u8, &keys.proof);
        self.server_signature = keys.server_signature;
        var proof_text: [proof_text_size]u8 = undefined;
        _ = base64.Encoder.encode(&proof_text, &keys.proof);
        const proof = std.fmt.bufPrint(self.out[without_proof.len..], ",p={s}", .{&proof_text}) catch
            unreachable; // As above.
        const message = self.out[0 .. without_proof.len + proof.len];
        self.state = .final_sent;
        assert(std.mem.endsWith(u8, message, &proof_text));
        assert(std.mem.find(u8, message, challenge.nonce) == "c=biws,r=".len);
        return message;
    }

    /// Checks the server-final message: "v=" and the server's signature in base64.
    pub fn verifyServerFinal(self: *Client, server_final: []const u8) Error!void {
        assert(self.state == .final_sent);
        if (server_final.len > message_size_max) return error.MessageInvalid;
        if (std.mem.startsWith(u8, server_final, "e=")) return error.ServerRejected;
        if (!std.mem.startsWith(u8, server_final, "v=")) return error.MessageInvalid;
        const text = server_final[2..];
        if (text.len != proof_text_size) return error.MessageInvalid;
        // 44 characters with "==" decode to 31 bytes: the size must be exactly a key's.
        const size = base64.Decoder.calcSizeForSlice(text) catch return error.MessageInvalid;
        if (size != key_size) return error.MessageInvalid;
        var signature: [key_size]u8 = undefined;
        base64.Decoder.decode(&signature, text) catch return error.MessageInvalid;
        if (!std.crypto.timing_safe.eql([key_size]u8, signature, self.server_signature)) {
            return error.ServerSignatureInvalid;
        }
        assert(self.first_bare_length > 0);
        assert(std.mem.startsWith(u8, self.first_bare[0..self.first_bare_length], "n="));
        self.state = .done;
    }
};

/// True for a password this client can send: 1 to credential_size_max bytes of printable
/// ASCII, the space included, which SASLprep leaves as it is.
pub fn passwordSupported(password: []const u8) bool {
    if (password.len == 0 or password.len > credential_size_max) return false;
    for (password) |byte| {
        if (byte < ' ' or byte > '~') return false;
    }
    assert(password[0] >= ' ');
    assert(password.len <= credential_size_max);
    return true;
}

const Challenge = struct { nonce: []const u8, salt: []const u8, iterations: u32 };

/// Splits server-first: "r=<nonce>,s=<salt>,i=<count>", nothing before or after.
fn parseServerFirst(message: []const u8, client_nonce: []const u8) Error!Challenge {
    assert(client_nonce.len > 0);
    assert(client_nonce.len <= client_nonce_size_max);
    if (message.len > message_size_max) return error.MessageInvalid;
    if (std.mem.startsWith(u8, message, "m=")) return error.ExtensionRefused;
    var parts = std.mem.splitScalar(u8, message, ',');
    const nonce = try attribute(parts.next(), 'r');
    const salt = try attribute(parts.next(), 's');
    const count = try attribute(parts.next(), 'i');
    if (parts.next() != null) return error.MessageInvalid;
    if (nonce.len > server_nonce_size_max) return error.NonceMismatch;
    if (nonce.len <= client_nonce.len) return error.NonceMismatch;
    if (!std.mem.startsWith(u8, nonce, client_nonce)) return error.NonceMismatch;
    if (!printable(nonce, ",")) return error.NonceMismatch;
    const challenge: Challenge = .{ .nonce = nonce, .salt = salt, .iterations = try parseIterations(count) };
    assert(std.mem.eql(u8, challenge.nonce[0..client_nonce.len], client_nonce));
    return challenge;
}

/// The value of one "<name>=<value>" part.
fn attribute(part: ?[]const u8, name: u8) Error![]const u8 {
    assert(name >= 'a' and name <= 'z');
    const text = part orelse return error.MessageInvalid;
    if (text.len < 2 or text[0] != name or text[1] != '=') return error.MessageInvalid;
    const value = text[2..];
    assert(value.ptr == text.ptr + 2);
    return value;
}

/// A plain decimal count: digits only, no sign, no leading zero, within the bounds.
fn parseIterations(text: []const u8) Error!u32 {
    assert(text.len <= message_size_max);
    // Ten digits hold any u32; more can't be in range.
    if (text.len == 0 or text.len > 10 or text[0] == '0') return error.IterationsInvalid;
    var value: u64 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return error.IterationsInvalid;
        value = value * 10 + (byte - '0');
    }
    if (value < iterations_min or value > iterations_max) return error.IterationsInvalid;
    const iterations: u32 = @intCast(value);
    assert(iterations >= iterations_min);
    return iterations;
}

fn decodeSalt(salt: *[salt_size_max]u8, text: []const u8) !u32 {
    assert(text.len <= message_size_max);
    const size = try base64.Decoder.calcSizeForSlice(text);
    if (size == 0 or size > salt_size_max) return error.SaltInvalid;
    try base64.Decoder.decode(salt[0..size], text);
    // Four characters carry three bytes, so a salt can't be longer than its text.
    assert(size < text.len);
    return @intCast(size);
}

const Keys = struct { proof: [key_size]u8, server_signature: [key_size]u8 };

/// RFC 5802's derivation from the salted password and the three messages that make up
/// AuthMessage, joined by commas.
fn deriveKeys(salted: *const [key_size]u8, auth_parts: [3][]const u8) Keys {
    assert(auth_parts[0].len > 0);
    assert(auth_parts[1].len > 0);
    var client_key: [key_size]u8 = undefined;
    HmacSha256.create(&client_key, "Client Key", salted);
    var stored_key: [key_size]u8 = undefined;
    Sha256.hash(&client_key, &stored_key, .{});
    var server_key: [key_size]u8 = undefined;
    HmacSha256.create(&server_key, "Server Key", salted);
    var keys: Keys = .{ .proof = undefined, .server_signature = undefined };
    var client_signature: [key_size]u8 = undefined;
    authMac(&client_signature, &stored_key, auth_parts);
    authMac(&keys.server_signature, &server_key, auth_parts);
    for (&keys.proof, client_key, client_signature) |*out, key, signature| out.* = key ^ signature;
    // The server checks the proof by undoing this XOR.
    assert((keys.proof[0] ^ client_signature[0]) == client_key[0]);
    std.crypto.secureZero(u8, &client_key);
    std.crypto.secureZero(u8, &stored_key);
    std.crypto.secureZero(u8, &server_key);
    std.crypto.secureZero(u8, &client_signature);
    return keys;
}

fn authMac(out: *[key_size]u8, key: *const [key_size]u8, auth_parts: [3][]const u8) void {
    assert(auth_parts[2].len > 0);
    var mac = HmacSha256.init(key);
    mac.update(auth_parts[0]);
    mac.update(",");
    mac.update(auth_parts[1]);
    mac.update(",");
    mac.update(auth_parts[2]);
    mac.final(out);
    assert(!std.mem.eql(u8, out, key));
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

// RFC 7677, section 3.
const rfc_user = "user";
const rfc_password = "pencil";
const rfc_nonce = "rOprNGfwEbeRWgbNEkqO";
const rfc_client_first = "n,,n=user,r=rOprNGfwEbeRWgbNEkqO";
const rfc_server_first = "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0," ++
    "s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096";
const rfc_client_final = "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0," ++
    "p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=";
const rfc_server_final = "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=";

/// `byte` written `count` times; call it at comptime.
fn repeat(comptime byte: u8, comptime count: u32) [count]u8 {
    const out: [count]u8 = @splat(byte);
    assert(count == 0 or out[0] == byte);
    assert(count == 0 or out[count - 1] == byte);
    return out;
}

fn rfcClientAtFinal() !Client {
    var client: Client = try .init(rfc_nonce);
    _ = try client.clientFirst(rfc_user);
    _ = try client.clientFinal(rfc_password, rfc_server_first);
    return client;
}

test "scram: RFC 7677's exchange, message for message" {
    var client: Client = try .init(rfc_nonce);
    try testing.expectEqualStrings(rfc_client_first, try client.clientFirst(rfc_user));
    try testing.expectEqualStrings(rfc_client_final, try client.clientFinal(rfc_password, rfc_server_first));
    try client.verifyServerFinal(rfc_server_final);
    try testing.expectEqual(State.done, client.state);
}

test "scram: a server signature off by one bit is refused" {
    var client = try rfcClientAtFinal();
    // 'G' to 'H' near the end changes one bit of the signature.
    try testing.expectError(error.ServerSignatureInvalid, client.verifyServerFinal(
        "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95H4=",
    ));
    try testing.expectEqual(State.final_sent, client.state);
}

test "scram: server-final errors and malformed signatures are named" {
    var client = try rfcClientAtFinal();
    try testing.expectError(error.ServerRejected, client.verifyServerFinal("e=invalid-proof"));
    try testing.expectError(error.MessageInvalid, client.verifyServerFinal("x=abc"));
    try testing.expectError(error.MessageInvalid, client.verifyServerFinal("v=6rriTRBi23WpRR"));
    try testing.expectError(error.MessageInvalid, client.verifyServerFinal(
        "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4!",
    ));
    try testing.expectEqual(State.final_sent, client.state);
}

test "scram: a different password gives a different proof and signature" {
    var client: Client = try .init(rfc_nonce);
    _ = try client.clientFirst(rfc_user);
    const final = try client.clientFinal("pencil2", rfc_server_first);
    try testing.expect(!std.mem.eql(u8, final, rfc_client_final));
    try testing.expectError(error.ServerSignatureInvalid, client.verifyServerFinal(rfc_server_final));
}

fn expectServerFirstError(expected: Error, server_first: []const u8) !void {
    var client: Client = try .init(rfc_nonce);
    _ = try client.clientFirst(rfc_user);
    try testing.expectError(expected, client.clientFinal(rfc_password, server_first));
    try testing.expectEqual(State.first_sent, client.state);
}

test "scram: server-first is refused for each broken part" {
    const n = "r=rOprNGfwEbeRWgbNEkqO%hv";
    const s = ",s=W22ZaJ0SNY7soEsUEjb6gQ==";
    try expectServerFirstError(error.ExtensionRefused, "m=x," ++ n ++ s ++ ",i=4096");
    try expectServerFirstError(error.MessageInvalid, n ++ s ++ ",i=4096,x=1");
    try expectServerFirstError(error.MessageInvalid, n ++ s);
    try expectServerFirstError(error.MessageInvalid, s[1..] ++ "," ++ n ++ ",i=4096");
    // The nonce: not the client's, only the client's, not printable.
    try expectServerFirstError(error.NonceMismatch, "r=XOprNGfwEbeRWgbNEkqO%hv" ++ s ++ ",i=4096");
    try expectServerFirstError(error.NonceMismatch, "r=" ++ rfc_nonce ++ s ++ ",i=4096");
    try expectServerFirstError(error.NonceMismatch, n ++ "\x7f" ++ s ++ ",i=4096");
    try expectServerFirstError(error.NonceMismatch, "r=" ++ rfc_nonce ++ comptime repeat('a', 109) ++ s ++ ",i=4096");
    // The salt: empty, not base64, too long.
    try expectServerFirstError(error.SaltInvalid, n ++ ",s=,i=4096");
    try expectServerFirstError(error.SaltInvalid, n ++ ",s=W22*,i=4096");
    try expectServerFirstError(error.SaltInvalid, n ++ ",s=" ++ comptime repeat('A', 84) ++ "AAA=,i=4096");
    // The count: under the floor, over the bound, signed, leading zero, not a number.
    try expectServerFirstError(error.IterationsInvalid, n ++ s ++ ",i=4095");
    try expectServerFirstError(error.IterationsInvalid, n ++ s ++ ",i=16385");
    try expectServerFirstError(error.IterationsInvalid, n ++ s ++ ",i=+4096");
    try expectServerFirstError(error.IterationsInvalid, n ++ s ++ ",i=04096");
    try expectServerFirstError(error.IterationsInvalid, n ++ s ++ ",i=");
    try expectServerFirstError(error.IterationsInvalid, n ++ s ++ ",i=99999999999");
}

test "scram: the bounds themselves are accepted" {
    // The longest server nonce and the largest salt still make a client-final.
    const nonce = "r=" ++ rfc_nonce ++ comptime repeat('a', server_nonce_size_max - rfc_nonce.len);
    var client: Client = try .init(rfc_nonce);
    _ = try client.clientFirst("");
    const final = try client.clientFinal("p", nonce ++ ",s=" ++ comptime repeat('A', 84) ++ "AA==,i=4096");
    try testing.expect(final.len <= message_size_max);
    try testing.expectEqual(State.final_sent, client.state);
}

test "scram: nonce, user and password are checked before anything is sent" {
    try testing.expectError(error.NonceInvalid, Client.init(""));
    try testing.expectError(error.NonceInvalid, Client.init("a,b"));
    try testing.expectError(error.NonceInvalid, Client.init("a b"));
    try testing.expectError(error.NonceInvalid, Client.init(&comptime repeat('a', client_nonce_size_max + 1)));
    var client: Client = try .init(rfc_nonce);
    try testing.expectError(error.UserInvalid, client.clientFirst("a=b"));
    try testing.expectError(error.UserInvalid, client.clientFirst("a,b"));
    try testing.expectError(error.UserInvalid, client.clientFirst(&comptime repeat('a', credential_size_max + 1)));
    try testing.expectEqualStrings("n,,n=,r=" ++ rfc_nonce, try client.clientFirst(""));
    try testing.expectError(error.PasswordUnsupported, client.clientFinal("", rfc_server_first));
    try testing.expectError(error.PasswordUnsupported, client.clientFinal("p\xc3\xa9", rfc_server_first));
    try testing.expectError(error.PasswordUnsupported, client.clientFinal("p\tq", rfc_server_first));
    _ = try client.clientFinal("a b", rfc_server_first);
}

test "scram: nonceFromRandom makes a nonce init takes" {
    const random: [nonce_random_size]u8 = @splat(0xfb);
    const nonce = nonceFromRandom(&random);
    try testing.expectEqual(@as(usize, 24), nonce.len);
    _ = try Client.init(&nonce);
}

test "scram: server messages over the size limit are refused before they are read" {
    const long = "r=" ++ rfc_nonce ++ "a,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096," ++ comptime repeat('x', message_size_max);
    try expectServerFirstError(error.MessageInvalid, long);
    var client = try rfcClientAtFinal();
    const signature = "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=";
    try testing.expectError(error.MessageInvalid, client.verifyServerFinal(
        signature ++ comptime repeat('x', message_size_max),
    ));
    try testing.expectError(error.MessageInvalid, client.verifyServerFinal(signature ++ ",x=1"));
    // 44 characters ending "==" decode to 31 bytes, one short of a signature.
    try testing.expectError(error.MessageInvalid, client.verifyServerFinal(
        "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95A==",
    ));
    try client.verifyServerFinal(signature);
}

test "scram: the iteration bound itself is accepted" {
    var client: Client = try .init(rfc_nonce);
    _ = try client.clientFirst(rfc_user);
    _ = try client.clientFinal(rfc_password, "r=" ++ rfc_nonce ++ "a,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=16384");
    try testing.expectEqual(State.final_sent, client.state);
}

test "scram: credentials at and past their bounds" {
    const at_bound = comptime repeat('a', credential_size_max);
    const past_bound = comptime repeat('a', credential_size_max + 1);
    var client: Client = try .init(&comptime repeat('a', client_nonce_size_max));
    try testing.expectError(error.UserInvalid, client.clientFirst("a b"));
    try testing.expectError(error.UserInvalid, client.clientFirst("a\x7f"));
    try testing.expectError(error.UserInvalid, client.clientFirst("a\xc3\xa9"));
    _ = try client.clientFirst(&at_bound);
    const server_first = "r=" ++ comptime repeat('a', client_nonce_size_max + 1) ++
        ",s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096";
    try testing.expectError(error.PasswordUnsupported, client.clientFinal(&past_bound, server_first));
    _ = try client.clientFinal(&at_bound, server_first);
}
