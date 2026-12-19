//! Fuzz target for the server's two SCRAM messages (`cc.pg.scram`): server-first through
//! `Client.clientFinal`, server-final through `Client.verifyServerFinal`.
//!
//! The run first builds a handful of honest exchanges, each with its own nonce, user,
//! password, salt and iteration count (one at `iterations_min`, one at `iterations_max`,
//! one password at the credential limit, one server nonce at its limit, one salt at its
//! limit). A model derives each exchange's keys with the standard library's PBKDF2, HMAC
//! and SHA-256, and the client's client-first and client-final must match it byte for byte.
//! Each iteration then takes one exchange and sends a server message drawn honest or with
//! one fault: a mandatory extension, an attribute missing, repeated, swapped, added or
//! misnamed, a nonce that doesn't extend ours, adds nothing, runs past its limit or holds
//! a bad byte, a salt that isn't base64, is empty or runs past its limit, an iteration
//! count at and past each limit or not a plain number, a message past the size limit, a
//! server error, a signature off by one bit or badly encoded, and random mutations. A
//! model with its own base64 decoder names the answer, and the client must give exactly
//! that answer. A bad password is mixed in, since it is checked before the message.
//!
//! An honest server-first costs a PBKDF2 run, so only `accepted_first_max` of them are
//! sent; a mutated message the model accepts is skipped and counted. The run fails with
//! `error.LimitMissed` unless every named error of both messages came up, along with the
//! counts one under and one over the limits, the nonce and salt past their limits, and
//! both messages past the size limit. Every loop is bounded; a failing seed replays.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const scram = cc.pg.scram;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.standard;

pub const Error = error{ Mismatch, LimitMissed };

const message_max: u32 = scram.message_size_max;
/// Room for a message up to 64 bytes past the limit, so the limit is crossed.
const text_max: u32 = message_max + 64;
const key_size: u32 = Sha256.digest_length;
const signature_text_size: u32 = base64.Encoder.calcSize(key_size);
const session_count: u32 = 6;
const accepted_first_max: u32 = 16;
/// server-first has three parts; a repeated or added one makes four.
const parts_max: u32 = 4;
const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

comptime {
    assert(alphabet.len == 64);
    assert(signature_text_size == 44);
    // The largest honest server-first, a repeated nonce and three mutations fit in a Text.
    assert(2 * (2 + scram.server_nonce_size_max) + 2 + 88 + 2 + 5 + 4 + 3 <= text_max);
    assert(session_count >= 5);
}

const Text = struct {
    bytes: [text_max]u8 = undefined,
    len: u32 = 0,

    fn slice(text: *const Text) []const u8 {
        assert(text.len <= text_max);
        return text.bytes[0..text.len];
    }

    fn append(text: *Text, more: []const u8) void {
        assert(text.len + more.len <= text_max);
        @memcpy(text.bytes[text.len..][0..more.len], more);
        text.len += @intCast(more.len);
    }

    fn push(text: *Text, byte: u8) void {
        assert(text.len < text_max);
        text.bytes[text.len] = byte;
        text.len += 1;
    }
};

const Session = struct {
    first_sent: scram.Client,
    final_sent: scram.Client,
    client_nonce: Text = .{},
    password: Text = .{},
    nonce: Text = .{},
    salt: Text = .{},
    iterations: u32 = 0,
    server_first: Text = .{},
    client_final: Text = .{},
    server_final: Text = .{},
};

const Counts = struct {
    iterations: u32 = 0,
    skipped: u32 = 0,
    first_accepted: u32 = 0,
    first_password: u32 = 0,
    first_message: u32 = 0,
    first_extension: u32 = 0,
    first_nonce: u32 = 0,
    first_salt: u32 = 0,
    first_iterations: u32 = 0,
    count_below: u32 = 0,
    count_above: u32 = 0,
    nonce_long: u32 = 0,
    salt_long: u32 = 0,
    first_long: u32 = 0,
    final_accepted: u32 = 0,
    final_rejected: u32 = 0,
    final_message: u32 = 0,
    final_signature: u32 = 0,
    final_long: u32 = 0,
};

fn fillFrom(random: std.Random, text: *Text, len: u32, excluded: []const u8) void {
    assert(excluded.len <= 2);
    var index: u32 = 0;
    while (index < len) : (index += 1) {
        var byte: u8 = '!' + random.uintLessThan(u8, '~' - '!' + 1);
        if (std.mem.findScalar(u8, excluded, byte) != null) byte = 'a';
        text.push(byte);
    }
}

fn appendBase64(text: *Text, bytes: []const u8) void {
    assert(bytes.len <= 96);
    var encoded: [128]u8 = undefined;
    text.append(base64.Encoder.encode(&encoded, bytes));
}

fn appendDecimal(text: *Text, value: u64) void {
    var digits: [20]u8 = undefined;
    const written = std.fmt.printInt(&digits, value, 10, .lower, .{});
    text.append(digits[0..written]);
}

// ---- The model ---------------------------------------------------------------------------

fn alphabetIndex(byte: u8) ?u8 {
    const index = std.mem.findScalar(u8, alphabet, byte) orelse return null;
    return @intCast(index);
}

/// Strict standard base64: whole groups of four, '=' only to pad the last group, and no
/// bits left over in a padded group. Returns the decoded size, or null.
fn modelDecode(text: []const u8, out: *[96]u8) ?u32 {
    if (text.len % 4 != 0 or text.len / 4 * 3 > out.len) return null;
    var size: u32 = 0;
    var group: u32 = 0;
    while (group < text.len / 4) : (group += 1) {
        const quad = text[group * 4 ..][0..4];
        const last = group + 1 == text.len / 4;
        const pads: u32 = if (last and quad[3] == '=') (if (quad[2] == '=') 2 else 1) else 0;
        var bits: u32 = 0;
        var index: u32 = 0;
        while (index < 4 - pads) : (index += 1) {
            bits = (bits << 6) | (alphabetIndex(quad[index]) orelse return null);
        }
        if (pads == 1 and bits & 0x3 != 0) return null;
        if (pads == 2 and bits & 0xf != 0) return null;
        bits <<= @intCast(6 * pads);
        var byte: u32 = 0;
        while (byte < 3 - pads) : (byte += 1) {
            out[size] = @truncate(bits >> @intCast(16 - 8 * byte));
            size += 1;
        }
    }
    return size;
}

fn modelPassword(password: []const u8) bool {
    if (password.len == 0 or password.len > scram.credential_size_max) return false;
    for (password) |byte| if (byte < ' ' or byte > '~') return false;
    return true;
}

fn modelPrintable(text: []const u8) bool {
    for (text) |byte| if (byte < '!' or byte > '~' or byte == ',') return false;
    return true;
}

fn modelIterations(text: []const u8) bool {
    if (text.len == 0 or text.len > 10 or text[0] == '0') return false;
    var value: u64 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return false;
        value = value * 10 + (byte - '0');
    }
    return value >= scram.iterations_min and value <= scram.iterations_max;
}

/// The error clientFinal must give, or null when it must accept. Checks in the order the
/// module's doc comments give: password, size, extension, shape, nonce, count, salt.
fn modelFirst(password: []const u8, message: []const u8, client_nonce: []const u8) ?scram.Error {
    if (!modelPassword(password)) return error.PasswordUnsupported;
    if (message.len > message_max) return error.MessageInvalid;
    if (std.mem.startsWith(u8, message, "m=")) return error.ExtensionRefused;
    var values: [3][]const u8 = undefined;
    var parts = std.mem.splitScalar(u8, message, ',');
    for (&values, "rsi") |*value, name| {
        const part = parts.next() orelse return error.MessageInvalid;
        if (part.len < 2 or part[0] != name or part[1] != '=') return error.MessageInvalid;
        value.* = part[2..];
    }
    if (parts.next() != null) return error.MessageInvalid;
    const nonce = values[0];
    if (nonce.len > scram.server_nonce_size_max or nonce.len <= client_nonce.len) return error.NonceMismatch;
    if (!std.mem.startsWith(u8, nonce, client_nonce) or !modelPrintable(nonce)) return error.NonceMismatch;
    if (!modelIterations(values[2])) return error.IterationsInvalid;
    var salt: [96]u8 = undefined;
    const salt_size = modelDecode(values[1], &salt) orelse return error.SaltInvalid;
    if (salt_size == 0 or salt_size > scram.salt_size_max) return error.SaltInvalid;
    return null;
}

/// The error verifyServerFinal must give, or null when it must accept.
fn modelFinal(message: []const u8, honest: []const u8) ?scram.Error {
    if (message.len > message_max) return error.MessageInvalid;
    if (std.mem.startsWith(u8, message, "e=")) return error.ServerRejected;
    if (!std.mem.startsWith(u8, message, "v=")) return error.MessageInvalid;
    var signature: [96]u8 = undefined;
    const size = modelDecode(message[2..], &signature) orelse return error.MessageInvalid;
    if (size != key_size) return error.MessageInvalid;
    var want: [96]u8 = undefined;
    assert(modelDecode(honest[2..], &want).? == key_size);
    if (!std.mem.eql(u8, signature[0..key_size], want[0..key_size])) return error.ServerSignatureInvalid;
    return null;
}

/// RFC 5802's keys for the session, written as client-final and server-final.
fn modelKeys(session: *Session, bare: []const u8, salt: []const u8) void {
    var salted: [key_size]u8 = undefined;
    std.crypto.pwhash.pbkdf2(&salted, session.password.slice(), salt, session.iterations, Hmac) catch unreachable;
    var client_key: [key_size]u8 = undefined;
    Hmac.create(&client_key, "Client Key", &salted);
    var stored_key: [key_size]u8 = undefined;
    Sha256.hash(&client_key, &stored_key, .{});
    var server_key: [key_size]u8 = undefined;
    Hmac.create(&server_key, "Server Key", &salted);
    var without_proof: Text = .{};
    without_proof.append("c=biws,r=");
    without_proof.append(session.nonce.slice());
    var auth: Text = .{};
    auth.append(bare);
    auth.push(',');
    auth.append(session.server_first.slice());
    auth.push(',');
    auth.append(without_proof.slice());
    var client_signature: [key_size]u8 = undefined;
    Hmac.create(&client_signature, auth.slice(), &stored_key);
    var proof: [key_size]u8 = undefined;
    for (&proof, client_key, client_signature) |*out, key, signature| out.* = key ^ signature;
    var server_signature: [key_size]u8 = undefined;
    Hmac.create(&server_signature, auth.slice(), &server_key);
    session.client_final.append(without_proof.slice());
    session.client_final.append(",p=");
    appendBase64(&session.client_final, &proof);
    session.server_final.append("v=");
    appendBase64(&session.server_final, &server_signature);
    assert(session.server_final.len == 2 + signature_text_size);
}

// ---- Honest exchanges --------------------------------------------------------------------

fn drawSessionText(random: std.Random, session: *Session, number: u32, user: *Text) void {
    if (number % 2 == 0) {
        var bytes: [scram.nonce_random_size]u8 = undefined;
        random.bytes(&bytes);
        session.client_nonce.append(&scram.nonceFromRandom(&bytes));
    } else {
        const len = if (number == 1) scram.client_nonce_size_max else 1 + random.uintLessThan(u32, 32);
        fillFrom(random, &session.client_nonce, len, ",");
    }
    fillFrom(random, user, random.uintAtMost(u32, 16), ",=");
    const password_len = if (number == 2) scram.credential_size_max else 1 + random.uintLessThan(u32, 40);
    var index: u32 = 0;
    while (index < password_len) : (index += 1) session.password.push(' ' + random.uintLessThan(u8, '~' - ' ' + 1));
    session.nonce.append(session.client_nonce.slice());
    const nonce_left = scram.server_nonce_size_max - session.client_nonce.len;
    fillFrom(random, &session.nonce, if (number == 3) nonce_left else 1 + random.uintLessThan(u32, @min(nonce_left, 24)), ",");
    session.iterations = switch (number) {
        0 => scram.iterations_min,
        1 => scram.iterations_max,
        else => scram.iterations_min + random.uintAtMost(u32, 64),
    };
}

fn initSession(random: std.Random, session: *Session, number: u32) Error!void {
    assert(number < session_count);
    var user: Text = .{};
    drawSessionText(random, session, number, &user);
    var salt: [scram.salt_size_max]u8 = undefined;
    const salt_len = if (number == 4) scram.salt_size_max else 1 + random.uintLessThan(u32, 32);
    random.bytes(salt[0..salt_len]);
    appendBase64(&session.salt, salt[0..salt_len]);
    session.server_first.append("r=");
    session.server_first.append(session.nonce.slice());
    session.server_first.append(",s=");
    session.server_first.append(session.salt.slice());
    session.server_first.append(",i=");
    appendDecimal(&session.server_first, session.iterations);
    var bare: Text = .{};
    bare.append("n=");
    bare.append(user.slice());
    bare.append(",r=");
    bare.append(session.client_nonce.slice());
    modelKeys(session, bare.slice(), salt[0..salt_len]);
    var client = scram.Client.init(session.client_nonce.slice()) catch return error.Mismatch;
    const first = client.clientFirst(user.slice()) catch return error.Mismatch;
    if (!std.mem.startsWith(u8, first, "n,,") or !std.mem.eql(u8, first[3..], bare.slice())) return error.Mismatch;
    session.first_sent = client;
    const final = client.clientFinal(session.password.slice(), session.server_first.slice()) catch return error.Mismatch;
    if (!std.mem.eql(u8, final, session.client_final.slice())) return error.Mismatch;
    session.final_sent = client;
    client.verifyServerFinal(session.server_final.slice()) catch return error.Mismatch;
    if (client.state != .done) return error.Mismatch;
}

// ---- server-first ------------------------------------------------------------------------

const FirstFault = enum {
    honest,
    extension,
    drop,
    repeat,
    swap,
    extra,
    trailing_comma,
    bad_name,
    no_equals,
    nonce_prefix,
    nonce_ours,
    nonce_long,
    nonce_byte,
    salt_char,
    salt_cut,
    salt_empty,
    salt_long,
    salt_padding,
    count,
    too_long,
    mutate,
    random,
};
const first_faults = std.enums.values(FirstFault);

const count_texts = [_][]const u8{
    "4095", "16385", "0", "04096", "+4096", "", "40960000000", "4294967296", "4096a", "-1", "4 96",
};

comptime {
    assert(scram.iterations_min == 4096 and scram.iterations_max == 16_384);
}

const Parts = struct {
    items: [parts_max]Text = undefined,
    count: u32 = 0,

    fn join(parts: *const Parts, out: *Text) void {
        assert(parts.count <= parts_max);
        var index: u32 = 0;
        while (index < parts.count) : (index += 1) {
            if (index > 0) out.push(',');
            out.append(parts.items[index].slice());
        }
    }
};

fn setPart(parts: *Parts, index: u32, name: []const u8, value: []const u8) void {
    assert(index < parts_max);
    parts.items[index] = .{};
    parts.items[index].append(name);
    parts.items[index].append(value);
}

/// Faults in the nonce, the salt and the count: each rewrites one part's value.
fn valueFault(random: std.Random, session: *const Session, fault: FirstFault, parts: *Parts) void {
    var value: Text = .{};
    switch (fault) {
        .nonce_prefix, .nonce_ours, .nonce_long, .nonce_byte => {
            value.append(if (fault == .nonce_ours) session.client_nonce.slice() else session.nonce.slice());
            if (fault == .nonce_prefix) {
                const at = random.uintLessThan(u32, session.client_nonce.len);
                value.bytes[at] = if (value.bytes[at] == 'Q') 'q' else 'Q';
            }
            if (fault == .nonce_long) fillFrom(random, &value, 1 + scram.server_nonce_size_max - session.nonce.len + random.uintLessThan(u32, 8), ",");
            if (fault == .nonce_byte) {
                const bad = [_]u8{ ' ', 0x7f, 0x00, 0x80, 0xff, '\n' };
                value.bytes[session.client_nonce.len + random.uintLessThan(u32, value.len - session.client_nonce.len)] = bad[random.uintLessThan(u32, bad.len)];
            }
            setPart(parts, 0, "r=", value.slice());
        },
        .salt_char, .salt_cut, .salt_empty, .salt_long, .salt_padding => {
            if (fault == .salt_long) {
                var salt: [96]u8 = undefined;
                const len = scram.salt_size_max + 1 + random.uintLessThan(u32, 24);
                random.bytes(salt[0..len]);
                appendBase64(&value, salt[0..len]);
            } else if (fault != .salt_empty) value.append(session.salt.slice());
            const bad = [_]u8{ '-', '_', '.', '*', ' ', '=', 0xff };
            if (fault == .salt_char) value.bytes[random.uintLessThan(u32, value.len)] = bad[random.uintLessThan(u32, bad.len)];
            if (fault == .salt_cut) value.len -= 1 + random.uintLessThan(u32, @min(value.len, 3));
            if (fault == .salt_padding) value.push('=');
            setPart(parts, 1, "s=", value.slice());
        },
        .count => setPart(parts, 2, "i=", count_texts[random.uintLessThan(u32, count_texts.len)]),
        else => unreachable,
    }
}

/// Faults in the message's shape: its attributes and the commas between them.
fn shapeFault(random: std.Random, fault: FirstFault, parts: *Parts) void {
    assert(parts.count == 3);
    const at = random.uintLessThan(u32, 3);
    switch (fault) {
        .drop => {
            var index = at;
            while (index + 1 < parts.count) : (index += 1) parts.items[index] = parts.items[index + 1];
            parts.count -= 1;
        },
        .repeat => {
            const copy = parts.items[at];
            var index: u32 = parts.count;
            const to = random.uintAtMost(u32, 3);
            while (index > to) : (index -= 1) parts.items[index] = parts.items[index - 1];
            parts.items[to] = copy;
            parts.count += 1;
        },
        .swap => std.mem.swap(Text, &parts.items[at], &parts.items[(at + 1 + random.uintLessThan(u32, 2)) % 3]),
        .extra => {
            setPart(parts, 3, if (random.boolean()) "e=" else "x=", "1");
            parts.count += 1;
        },
        .trailing_comma => {
            parts.items[3] = .{};
            parts.count += 1;
        },
        .bad_name => parts.items[at].bytes[0] = "RSIabzm=,"[random.uintLessThan(u32, 9)],
        .no_equals => parts.items[at].bytes[1] = ":-! \x00"[random.uintLessThan(u32, 5)],
        else => unreachable,
    }
}

/// One to three bytes replaced, put in or taken out.
fn mutate(random: std.Random, message: *Text) void {
    var round: u32 = 0;
    const rounds = 1 + random.uintLessThan(u32, 3);
    while (round < rounds) : (round += 1) {
        const choice = random.uintLessThan(u8, 3);
        if (message.len == 0 or choice == 1) {
            const at = random.uintAtMost(u32, message.len);
            std.mem.copyBackwards(u8, message.bytes[at + 1 .. message.len + 1], message.bytes[at..message.len]);
            message.bytes[at] = random.int(u8);
            message.len += 1;
        } else if (choice == 0) {
            message.bytes[random.uintLessThan(u32, message.len)] = random.int(u8);
        } else {
            const at = random.uintLessThan(u32, message.len);
            std.mem.copyForwards(u8, message.bytes[at .. message.len - 1], message.bytes[at + 1 .. message.len]);
            message.len -= 1;
        }
    }
}

fn randomMessage(random: std.Random, message: *Text) void {
    const len = random.uintAtMost(u32, 80);
    if (random.boolean()) return fillFrom(random, message, len, "");
    var index: u32 = 0;
    while (index < len) : (index += 1) message.push(random.int(u8));
}

fn buildFirst(random: std.Random, session: *const Session, fault: FirstFault, message: *Text) void {
    assert(message.len == 0);
    if (fault == .random) return randomMessage(random, message);
    var parts: Parts = .{ .count = 3 };
    setPart(&parts, 0, "r=", session.nonce.slice());
    setPart(&parts, 1, "s=", session.salt.slice());
    var count: Text = .{};
    appendDecimal(&count, session.iterations);
    setPart(&parts, 2, "i=", count.slice());
    switch (fault) {
        .honest, .mutate, .random => {},
        .extension => message.append("m=ext,"),
        .drop, .repeat, .swap, .extra, .trailing_comma, .bad_name, .no_equals => shapeFault(random, fault, &parts),
        .too_long => {
            // 'A's in whole groups keep the salt base64 while the message runs long.
            const want = message_max + 1 + random.uintLessThan(u32, 60);
            while (session.server_first.len + parts.items[1].len - (2 + session.salt.len) < want) parts.items[1].append("AAAA");
        },
        else => valueFault(random, session, fault, &parts),
    }
    parts.join(message);
    if (fault == .mutate) mutate(random, message);
    assert(message.len <= text_max);
}

fn drawPassword(random: std.Random, session: *const Session, password: *Text) bool {
    if (random.uintLessThan(u8, 16) != 0) {
        password.append(session.password.slice());
        return false;
    }
    switch (random.uintLessThan(u8, 3)) {
        0 => {},
        1 => fillFrom(random, password, scram.credential_size_max + 1, ""),
        else => {
            fillFrom(random, password, 1 + random.uintLessThan(u32, 20), "");
            const bad = [_]u8{ 0x00, '\t', 0x1f, 0x7f, 0x80, 0xff };
            password.bytes[random.uintLessThan(u32, password.len)] = bad[random.uintLessThan(u32, bad.len)];
        },
    }
    return true;
}

fn countFirst(counts: *Counts, err: scram.Error, message: []const u8) void {
    switch (err) {
        error.PasswordUnsupported => counts.first_password += 1,
        error.MessageInvalid => counts.first_message += 1,
        error.ExtensionRefused => counts.first_extension += 1,
        error.NonceMismatch => counts.first_nonce += 1,
        error.SaltInvalid => counts.first_salt += 1,
        error.IterationsInvalid => counts.first_iterations += 1,
        else => unreachable,
    }
    if (err == error.MessageInvalid and message.len > message_max) counts.first_long += 1;
    if (err == error.IterationsInvalid and std.mem.endsWith(u8, message, ",i=4095")) counts.count_below += 1;
    if (err == error.IterationsInvalid and std.mem.endsWith(u8, message, ",i=16385")) counts.count_above += 1;
    if (err == error.NonceMismatch and message.len > 2 and
        (std.mem.findScalar(u8, message, ',') orelse message.len) - 2 > scram.server_nonce_size_max) counts.nonce_long += 1;
}

fn firstStep(random: std.Random, session: *const Session, counts: *Counts) Error!void {
    const fault = first_faults[random.uintLessThan(u32, first_faults.len)];
    var message: Text = .{};
    buildFirst(random, session, fault, &message);
    var password: Text = .{};
    const password_bad = drawPassword(random, session, &password);
    var client = session.first_sent;
    if (modelFirst(password.slice(), message.slice(), session.client_nonce.slice())) |want| {
        if (client.clientFinal(password.slice(), message.slice())) |_| return error.Mismatch else |err| {
            if (err != want) return error.Mismatch;
        }
        countFirst(counts, want, message.slice());
        if (fault == .salt_long and want == error.SaltInvalid) counts.salt_long += 1;
        return;
    }
    assert(!password_bad);
    if (!std.mem.eql(u8, message.slice(), session.server_first.slice()) or counts.first_accepted >= accepted_first_max) {
        counts.skipped += 1;
        return;
    }
    const final = client.clientFinal(password.slice(), message.slice()) catch return error.Mismatch;
    if (!std.mem.eql(u8, final, session.client_final.slice())) return error.Mismatch;
    counts.first_accepted += 1;
}

// ---- server-final ------------------------------------------------------------------------

const FinalFault = enum { honest, rejected, flip_bit, prefix, length, bad_char, double_pad, no_pad, dirty_bits, too_long, mutate, random };
const final_faults = std.enums.values(FinalFault);

fn buildFinal(random: std.Random, session: *const Session, fault: FinalFault, message: *Text) void {
    assert(message.len == 0);
    const last = 2 + signature_text_size - 1;
    if (fault != .rejected and fault != .too_long and fault != .random) message.append(session.server_final.slice());
    switch (fault) {
        .honest, .mutate => {},
        .rejected => {
            message.append("e=");
            fillFrom(random, message, random.uintAtMost(u32, 40), "");
        },
        .flip_bit => {
            var signature: [key_size]u8 = undefined;
            base64.Decoder.decode(&signature, message.slice()[2..]) catch unreachable;
            signature[random.uintLessThan(u32, key_size)] ^= @as(u8, 1) << random.int(u3);
            message.len = 2;
            appendBase64(message, &signature);
        },
        .prefix => {
            const prefixes = [_][]const u8{ "x=", "V=", "v:", "=v", "e:", "  " };
            @memcpy(message.bytes[0..2], prefixes[random.uintLessThan(u32, prefixes.len)]);
            if (random.uintLessThan(u8, 4) == 0) message.len = random.uintAtMost(u32, 2);
        },
        .length => if (random.boolean()) {
            message.len -= 1;
        } else message.push(alphabet[random.uintLessThan(u32, 64)]),
        .bad_char => message.bytes[2 + random.uintLessThan(u32, last - 2)] = "-_.* =\x00"[random.uintLessThan(u32, 7)],
        .double_pad => message.bytes[last - 1] = '=',
        .no_pad => message.bytes[last] = alphabet[random.uintLessThan(u32, 64)],
        // A 32-byte signature leaves two bits in its last character, which must be zero.
        .dirty_bits => message.bytes[last - 1] = alphabet[(alphabetIndex(message.bytes[last - 1]).? & 0x3c) | (1 + random.uintLessThan(u8, 3))],
        .too_long => {
            message.append(if (random.boolean()) "e=" else "v=");
            fillFrom(random, message, message_max - 1 + random.uintLessThan(u32, 60), "");
        },
        .random => randomMessage(random, message),
    }
    if (fault == .mutate) mutate(random, message);
}

fn finalStep(random: std.Random, session: *const Session, counts: *Counts) Error!void {
    const fault = final_faults[random.uintLessThan(u32, final_faults.len)];
    var message: Text = .{};
    buildFinal(random, session, fault, &message);
    var client = session.final_sent;
    const want = modelFinal(message.slice(), session.server_final.slice());
    if (client.verifyServerFinal(message.slice())) |_| {
        if (want != null or client.state != .done) return error.Mismatch;
        counts.final_accepted += 1;
        return;
    } else |err| {
        if (want == null or err != want.?) return error.Mismatch;
        if (client.state != .final_sent) return error.Mismatch;
    }
    switch (want.?) {
        error.ServerRejected => counts.final_rejected += 1,
        error.MessageInvalid => counts.final_message += 1,
        error.ServerSignatureInvalid => counts.final_signature += 1,
        else => unreachable,
    }
    if (message.len > message_max) counts.final_long += 1;
}

fn reachedAll(counts: *const Counts) bool {
    const all = [_]u32{
        counts.first_accepted, counts.first_password, counts.first_message,    counts.first_extension,
        counts.first_nonce,    counts.first_salt,     counts.first_iterations, counts.count_below,
        counts.count_above,    counts.nonce_long,     counts.salt_long,        counts.first_long,
        counts.final_accepted, counts.final_rejected, counts.final_message,    counts.final_signature,
        counts.final_long,
    };
    for (all) |count| if (count == 0) return false;
    return true;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x5c7a_3000_5c7a_3000);
    const random = prng.random();
    var sessions: [session_count]Session = undefined;
    for (&sessions, 0..) |*session, number| {
        session.* = .{ .first_sent = undefined, .final_sent = undefined };
        initSession(random, session, @intCast(number)) catch |err| {
            std.debug.print("fuzz scram: seed={d} honest exchange {d} failed\n", .{ seed, number });
            return err;
        };
    }
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        const session = &sessions[random.uintLessThan(u32, session_count)];
        const result = if (random.uintLessThan(u8, 8) < 5) firstStep(random, session, &counts) else finalStep(random, session, &counts);
        result catch |err| {
            std.debug.print("fuzz scram: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz scram: seed={d} first: accepted={d} skipped={d} password={d} message={d} extension={d} nonce={d} salt={d} count={d} (4095={d} 16385={d}) nonce long={d} salt long={d} long={d}; final: accepted={d} rejected={d} message={d} signature={d} long={d}\n", .{
        seed,                    counts.first_accepted,  counts.skipped,        counts.first_password,
        counts.first_message,    counts.first_extension, counts.first_nonce,    counts.first_salt,
        counts.first_iterations, counts.count_below,     counts.count_above,    counts.nonce_long,
        counts.salt_long,        counts.first_long,      counts.final_accepted, counts.final_rejected,
        counts.final_message,    counts.final_signature, counts.final_long,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
