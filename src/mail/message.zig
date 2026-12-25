//! One email as the queue keeps it: what it is, who it goes to, and its words.
//!
//! Job:
//!   Check a caller's message against its limits, lay it out as one plaintext (the
//!   recipient's length byte and bytes, the subject's length byte and bytes, the text's two
//!   length bytes, little-endian, and bytes), and seal that as one blob with
//!   src/tokens/seal.zig, bound to its row's user and kind, so a queued message opens only
//!   for the row it was queued in, never as a token, and no token opens as a message.
//!
//! Inputs:
//!   A `Kind`, the user's ID, and the caller's recipient, subject and text; random bytes
//!   from the I/O boundary for the nonce; sealed rows read back, which are outside data.
//!
//! Outputs:
//!   A `Sealed` blob to store, or a `Message` opened into a buffer the caller wipes; a
//!   named error for each way a message or a stored blob can be wrong. No error and no log
//!   line carries the address, the subject or the text.
//!
//! Limits (src/constants.zig):
//!   mail_recipient_size_max, mail_subject_size_max, mail_text_size_max,
//!   mail_message_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const seal = @import("../tokens/seal.zig");
const Keys = @import("../tokens/keys.zig").Keys;

pub const recipient_size_max: u32 = constants.mail_recipient_size_max;
pub const subject_size_max: u32 = constants.mail_subject_size_max;
pub const text_size_max: u32 = constants.mail_text_size_max;
pub const size_max: u32 = constants.mail_message_size_max;

comptime {
    assert(recipient_size_max <= std.math.maxInt(u8));
    assert(subject_size_max <= std.math.maxInt(u8));
    assert(text_size_max <= std.math.maxInt(u16));
    assert(size_max == 1 + recipient_size_max + 1 + subject_size_max + 2 + text_size_max);
}

/// What an email is, fixed at compile time: stored in the queue row and bound into the
/// sealed blob. Each kind has its own kind in src/tokens/seal.zig.
pub const Kind = enum(u8) {
    /// Asks a pilot to confirm their contact address by a one-time link.
    contact_confirm = 1,
    /// Leadership checking in on a pilot who hasn't been seen (src/admin/checkin.zig).
    checkin = 2,
    /// A person's new alerts (src/alerts/mail.zig).
    alerts = 3,

    pub fn sealKind(kind: Kind) seal.Kind {
        const sealed: seal.Kind = switch (kind) {
            .contact_confirm => .mail_contact_confirm,
            .checkin => .mail_checkin,
            .alerts => .mail_alerts,
        };
        assert(@backingInt(sealed) >= 16);
        return sealed;
    }

    /// A kind read back from a row: null for any number this build doesn't know.
    pub fn fromInt(value: i16) ?Kind {
        if (value < 1 or value > std.math.maxInt(u8)) return null;
        const byte: u8 = @intCast(value);
        return std.enums.fromInt(Kind, byte);
    }
};

comptime {
    for (std.enums.values(Kind)) |kind| assert(@backingInt(kind.sealKind()) >= 16);
}

pub const Error = error{
    /// The recipient is shorter than a@b, longer than 254 bytes, or not one printable
    /// ASCII address with a single @ that neither starts nor ends it.
    RecipientInvalid,
    /// The subject is empty, longer than 120 bytes, not UTF-8, or holds a control character.
    SubjectInvalid,
    /// The text is empty, longer than 8 KiB, not UTF-8, or holds a control character other
    /// than a newline or a tab.
    TextInvalid,
};

/// A message in the clear. Its slices point into the caller's memory.
pub const Message = struct {
    recipient: []const u8,
    subject: []const u8,
    text: []const u8,

    /// Checks every part against its limits, in the order they are laid out.
    pub fn check(message: *const Message) Error!void {
        if (!recipientValid(message.recipient)) return error.RecipientInvalid;
        if (!lineValid(message.subject, subject_size_max)) return error.SubjectInvalid;
        if (!textValid(message.text)) return error.TextInvalid;
        assert(message.recipient.len <= recipient_size_max);
        assert(message.text.len <= text_size_max);
    }

    /// The plaintext's length, once checked.
    pub fn encodedLength(message: *const Message) u32 {
        assert(message.recipient.len > 0 and message.subject.len > 0 and message.text.len > 0);
        const len: u32 = @intCast(1 + message.recipient.len + 1 + message.subject.len + 2 + message.text.len);
        assert(len <= size_max);
        return len;
    }

    /// Lays the checked message out in `out`; returns its length.
    pub fn encode(message: *const Message, out: *[size_max]u8) u32 {
        const len = message.encodedLength();
        var at: u32 = 0;
        out[at] = @intCast(message.recipient.len);
        at += 1;
        @memcpy(out[at..][0..message.recipient.len], message.recipient);
        at += @intCast(message.recipient.len);
        out[at] = @intCast(message.subject.len);
        at += 1;
        @memcpy(out[at..][0..message.subject.len], message.subject);
        at += @intCast(message.subject.len);
        std.mem.writeInt(u16, out[at..][0..2], @intCast(message.text.len), .little);
        at += 2;
        @memcpy(out[at..][0..message.text.len], message.text);
        at += @intCast(message.text.len);
        assert(at == len);
        return len;
    }
};

pub const DecodeError = error{
    /// An opened blob whose lengths don't add up, or whose parts fail their checks.
    MessageMalformed,
};

/// Reads an opened plaintext back. A blob that opened was sealed by this app, but it is
/// still checked part by part, since a key in the wrong hands could seal anything.
pub fn decode(bytes: []const u8) DecodeError!Message {
    assert(bytes.len <= size_max);
    if (bytes.len < 1) return error.MessageMalformed;
    const recipient_len: u32 = bytes[0];
    var at: u32 = 1;
    if (bytes.len < at + recipient_len + 1) return error.MessageMalformed;
    const recipient = bytes[at..][0..recipient_len];
    at += recipient_len;
    const subject_len: u32 = bytes[at];
    at += 1;
    if (bytes.len < at + subject_len + 2) return error.MessageMalformed;
    const subject = bytes[at..][0..subject_len];
    at += subject_len;
    const text_len: u32 = std.mem.readInt(u16, bytes[at..][0..2], .little);
    at += 2;
    if (bytes.len != at + text_len) return error.MessageMalformed;
    const message: Message = .{ .recipient = recipient, .subject = subject, .text = bytes[at..][0..text_len] };
    message.check() catch return error.MessageMalformed;
    assert(message.encodedLength() == bytes.len);
    return message;
}

/// A sealed message: what a queue row stores beside its key ID.
pub const Sealed = struct {
    key_id: u8,
    nonce: [seal.nonce_length]u8,
    tag: [seal.tag_length]u8,
    ciphertext: [size_max]u8,
    len: u16,

    pub fn ciphertextSlice(sealed: *const Sealed) []const u8 {
        assert(sealed.len > 0);
        assert(sealed.len <= size_max);
        return sealed.ciphertext[0..sealed.len];
    }

    pub fn stored(sealed: *const Sealed) seal.Stored {
        assert(sealed.len > 0);
        assert(sealed.len <= size_max);
        return .{
            .version = seal.version,
            .key_id = sealed.key_id,
            .nonce = &sealed.nonce,
            .tag = &sealed.tag,
            .ciphertext = sealed.ciphertextSlice(),
        };
    }
};

pub const SealError = Error || seal.SealError;

/// Checks `message` and seals it as `kind` for `user_id` under the current key into `out`.
/// The plaintext is laid out in a buffer that is wiped before this returns.
pub fn sealMessage(
    comptime IO: type,
    io_instance: *IO,
    keys: *const Keys,
    kind: Kind,
    user_id: u64,
    message: *const Message,
    out: *Sealed,
) SealError!void {
    assert(user_id > 0);
    assert(keys.count >= 1);
    try message.check();
    var plain: [size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &plain);
    const len = message.encode(&plain);
    out.len = @intCast(len);
    out.ciphertext = @splat(0);
    out.key_id = try seal.sealBytes(IO, io_instance, keys, kind.sealKind(), user_id, plain[0..len], &out.nonce, &out.tag, out.ciphertext[0..len]);
    assert(out.key_id == keys.current());
}

pub const OpenError = seal.OpenError || DecodeError;

/// Opens a stored blob of `kind` for `user_id` into `plain`, and reads the message back;
/// the message's slices point into `plain`, which the caller wipes once it is sent. On any
/// error `plain` is wiped.
pub fn openMessage(keys: *const Keys, stored: seal.Stored, kind: Kind, user_id: u64, plain: *[size_max]u8) OpenError!Message {
    assert(keys.count >= 1);
    assert(user_id > 0);
    errdefer std.crypto.secureZero(u8, plain);
    const len = try seal.openBytes(keys, stored, kind.sealKind(), user_id, plain);
    const message = try decode(plain[0..len]);
    assert(message.recipient.ptr == plain[1..].ptr);
    return message;
}

/// Printable ASCII with one @ inside it, and none of the characters that would need
/// quoting in an address or escaping in JSON: space, quotes, backslash, angle brackets,
/// comma, semicolon or parentheses.
fn recipientValid(text: []const u8) bool {
    assert(recipient_size_max >= 3);
    if (text.len < 3 or text.len > recipient_size_max) return false;
    var ats: u32 = 0;
    for (text) |byte| {
        if (byte <= ' ' or byte >= 0x7f) return false;
        switch (byte) {
            '"', '\\', '<', '>', ',', ';', '(', ')' => return false,
            '@' => ats += 1,
            else => {},
        }
    }
    const at = std.mem.findScalar(u8, text, '@') orelse return false;
    return ats == 1 and at > 0 and at < text.len - 1;
}

/// One line of UTF-8 text: no control character at all.
fn lineValid(text: []const u8, size: u32) bool {
    assert(size > 0);
    if (text.len == 0 or text.len > size) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    return controlFree(text, false);
}

fn textValid(text: []const u8) bool {
    assert(text_size_max > 0);
    if (text.len == 0 or text.len > text_size_max) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    return controlFree(text, true);
}

/// No byte below 0x20 (but newline and tab when `breaks`), no 0x7f and no C1 control
/// (U+0080 to U+009F). `text` is valid UTF-8, so a 0xc2 byte always leads a pair.
fn controlFree(text: []const u8, breaks: bool) bool {
    assert(std.unicode.utf8ValidateSlice(text));
    assert(text.len > 0);
    for (text, 0..) |byte, index| {
        if (byte < 0x20) {
            if (breaks and (byte == '\n' or byte == '\t')) continue;
            return false;
        }
        if (byte == 0x7f) return false;
        if (byte == 0xc2 and text[index + 1] >= 0x80 and text[index + 1] <= 0x9f) return false;
    }
    return true;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const keys_file = @import("../tokens/keys.zig");

pub const TestRandom = struct {
    prng: std.Random.DefaultPrng = .init(0x3a11),
    fail: bool = false,

    pub fn randomBytes(self: *TestRandom, buffer: []u8) io.RandomError!void {
        assert(buffer.len > 0 and buffer.len <= constants.io_random_bytes_max);
        if (self.fail) return error.RandomUnavailable;
        self.prng.random().bytes(buffer);
    }
};

pub fn testKeys(out: *Keys) !void {
    const file = keys_file.testFile(1, 1);
    try Keys.parse(&file, out);
}

const sample: Message = .{ .recipient = "pilot@example.org", .subject = "Confirm your address", .text = "Open this link:\n\thttps://auth.example.org/c/x\n" };

test "message: a sealed message opens again for its own user and kind" {
    var keys: Keys = undefined;
    try testKeys(&keys);
    var random: TestRandom = .{};
    var sealed: Sealed = undefined;
    try sealMessage(TestRandom, &random, &keys, .contact_confirm, 42, &sample, &sealed);
    try testing.expectEqual(sample.encodedLength(), sealed.len);
    try testing.expect(std.mem.find(u8, sealed.ciphertextSlice(), "pilot@") == null);
    var plain: [size_max]u8 = undefined;
    const opened = try openMessage(&keys, sealed.stored(), .contact_confirm, 42, &plain);
    try testing.expectEqualStrings(sample.recipient, opened.recipient);
    try testing.expectEqualStrings(sample.subject, opened.subject);
    try testing.expectEqualStrings(sample.text, opened.text);
}

test "message: another user, a token kind or a tampered blob fails, and the buffer is wiped" {
    var keys: Keys = undefined;
    try testKeys(&keys);
    var random: TestRandom = .{};
    var sealed: Sealed = undefined;
    try sealMessage(TestRandom, &random, &keys, .contact_confirm, 42, &sample, &sealed);
    var plain: [size_max]u8 = @splat('x');
    try testing.expectError(error.AuthenticationFailed, openMessage(&keys, sealed.stored(), .contact_confirm, 43, &plain));
    try testing.expect(std.mem.allEqual(u8, &plain, 0));
    // The same blob as a token, under the user's ID as a character, doesn't open either.
    var token: seal.Plain = .{};
    var short = sealed;
    short.len = 40;
    try testing.expectError(error.AuthenticationFailed, seal.open(&keys, short.stored(), .esi_refresh, 42, &token));
    var tampered = sealed;
    tampered.ciphertext[3] ^= 1;
    try testing.expectError(error.AuthenticationFailed, openMessage(&keys, tampered.stored(), .contact_confirm, 42, &plain));
    // A token sealed for character 42 doesn't open as a message.
    var token_row: seal.Sealed = undefined;
    var encoded: [size_max]u8 = undefined;
    const len = sample.encode(&encoded);
    try testing.expect(len <= seal.token_size_max);
    try seal.seal(TestRandom, &random, &keys, .esi_refresh, 42, encoded[0..len], &token_row);
    try testing.expectError(error.AuthenticationFailed, openMessage(&keys, token_row.stored(), .contact_confirm, 42, &plain));
    random.fail = true;
    try testing.expectError(error.RandomUnavailable, sealMessage(TestRandom, &random, &keys, .contact_confirm, 42, &sample, &sealed));
}

test "message: each part is checked against its limits, in order" {
    const longest_text: [text_size_max]u8 = @splat('t');
    const longest_subject: [subject_size_max]u8 = @splat('s');
    var longest_recipient: [recipient_size_max]u8 = @splat('r');
    longest_recipient[100] = '@';
    const good: Message = .{ .recipient = &longest_recipient, .subject = &longest_subject, .text = &longest_text };
    try good.check();
    try testing.expectEqual(size_max, good.encodedLength());
    const Case = struct { message: Message, expected: Error };
    const cases = [_]Case{
        .{ .message = .{ .recipient = "a@", .subject = "s", .text = "t" }, .expected = error.RecipientInvalid },
        .{ .message = .{ .recipient = "@ab", .subject = "s", .text = "t" }, .expected = error.RecipientInvalid },
        .{ .message = .{ .recipient = "a@b@c", .subject = "s", .text = "t" }, .expected = error.RecipientInvalid },
        .{ .message = .{ .recipient = "a b@c", .subject = "s", .text = "t" }, .expected = error.RecipientInvalid },
        .{ .message = .{ .recipient = "a\"@c", .subject = "s", .text = "t" }, .expected = error.RecipientInvalid },
        .{ .message = .{ .recipient = "ab.c", .subject = "s", .text = "t" }, .expected = error.RecipientInvalid },
        .{ .message = .{ .recipient = "a@é", .subject = "s", .text = "t" }, .expected = error.RecipientInvalid },
        .{ .message = .{ .recipient = "a@b", .subject = "", .text = "t" }, .expected = error.SubjectInvalid },
        .{ .message = .{ .recipient = "a@b", .subject = "a\nb", .text = "t" }, .expected = error.SubjectInvalid },
        .{ .message = .{ .recipient = "a@b", .subject = "\xc2\x85", .text = "t" }, .expected = error.SubjectInvalid },
        .{ .message = .{ .recipient = "a@b", .subject = "\xff", .text = "t" }, .expected = error.SubjectInvalid },
        .{ .message = .{ .recipient = "a@b", .subject = "s", .text = "" }, .expected = error.TextInvalid },
        .{ .message = .{ .recipient = "a@b", .subject = "s", .text = "a\rb" }, .expected = error.TextInvalid },
        .{ .message = .{ .recipient = "a@b", .subject = "s", .text = "\x7f" }, .expected = error.TextInvalid },
        // Both wrong: the recipient is named first.
        .{ .message = .{ .recipient = "ab", .subject = "", .text = "t" }, .expected = error.RecipientInvalid },
    };
    for (cases) |case| try testing.expectError(case.expected, case.message.check());
    var too_long: [recipient_size_max + 1]u8 = @splat('r');
    too_long[5] = '@';
    try testing.expectError(error.RecipientInvalid, (Message{ .recipient = &too_long, .subject = "s", .text = "t" }).check());
    const long_subject: [subject_size_max + 1]u8 = @splat('s');
    try testing.expectError(error.SubjectInvalid, (Message{ .recipient = "a@b", .subject = &long_subject, .text = "t" }).check());
    const long_text: [text_size_max + 1]u8 = @splat('t');
    try testing.expectError(error.TextInvalid, (Message{ .recipient = "a@b", .subject = "s", .text = &long_text }).check());
}

test "message: decode refuses lengths that don't add up" {
    var plain: [size_max]u8 = undefined;
    const len = sample.encode(&plain);
    const decoded = try decode(plain[0..len]);
    try testing.expectEqualStrings(sample.text, decoded.text);
    try testing.expectError(error.MessageMalformed, decode(plain[0 .. len - 1]));
    try testing.expectError(error.MessageMalformed, decode(plain[0..0]));
    var longer = plain;
    longer[len] = 'x';
    try testing.expectError(error.MessageMalformed, decode(longer[0 .. len + 1]));
    var bad = plain;
    bad[0] = 200;
    try testing.expectError(error.MessageMalformed, decode(bad[0..len]));
    var bad_recipient = plain;
    bad_recipient[1] = ' ';
    try testing.expectError(error.MessageMalformed, decode(bad_recipient[0..len]));
}

test "message: kinds read back from a row" {
    try testing.expectEqual(@as(?Kind, .contact_confirm), Kind.fromInt(1));
    try testing.expectEqual(@as(?Kind, null), Kind.fromInt(0));
    try testing.expectEqual(@as(?Kind, .checkin), Kind.fromInt(2));
    try testing.expectEqual(@as(?Kind, .alerts), Kind.fromInt(3));
    try testing.expectEqual(@as(?Kind, null), Kind.fromInt(4));
    try testing.expectEqual(@as(?Kind, null), Kind.fromInt(-1));
    try testing.expectEqual(@as(?Kind, null), Kind.fromInt(300));
    try testing.expectEqual(seal.Kind.mail_contact_confirm, Kind.contact_confirm.sealKind());
    try testing.expectEqual(seal.Kind.mail_checkin, Kind.checkin.sealKind());
}
