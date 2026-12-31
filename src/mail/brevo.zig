//! The Brevo adapter (roadmap core 65): one queued message as a request to Brevo's HTTPS
//! API, and Brevo's answer as what the queue does next.
//!
//! Job:
//!   Write POST https://api.brevo.com/v3/smtp/email with the api-key header and a JSON body
//!   naming the sender, the one recipient, the subject, the text as textContent and as
//!   minimal escaped htmlContent (Brevo requires htmlContent without a template), and the
//!   row's idempotency key in the body's headers. A message with a topic carries its
//!   unsubscribe link there too, as List-Unsubscribe with List-Unsubscribe-Post:
//!   List-Unsubscribe=One-Click (RFC 8058); if Brevo drops them, the link in the text works. Read the answer as an `Outcome`: 201 or
//!   202 is sent, and so is an answer that names a duplicate (Brevo already took a request
//!   with this key); no answer, 429 or 5xx tries again; 400 drops the message, except
//!   not_enough_credits, which waits; 401 or 403 means the key is refused.
//!
//! Inputs:
//!   The API key and the sender, checked at startup (`Settings`); a message opened from the
//!   queue; the outgoing pool's result and the reply's bytes.
//!
//! Outputs:
//!   The request's bytes in the caller's buffer, which holds the key and the address until
//!   the caller wipes it; an `Outcome` with the HTTP status, the only part of an answer a
//!   log line may name.
//!
//! Limits (src/constants.zig):
//!   mail_request_size_max, mail_reply_size_max, mail_api_key_size_max,
//!   mail_sender_name_size_max.

const std = @import("std");
const fits = @import("../fits.zig");
const unsubscribe = @import("unsubscribe.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const tls = @import("../net/tls.zig");
const reply = @import("../net/reply.zig");
const message = @import("message.zig");
const queue = @import("queue.zig");

pub const request_size_max: u32 = constants.mail_request_size_max;
pub const reply_size_max: u32 = constants.mail_reply_size_max;
pub const api_key_size_max: u32 = constants.mail_api_key_size_max;
pub const sender_name_size_max: u32 = constants.mail_sender_name_size_max;

const head_start = "POST /v3/smtp/email HTTP/1.1\r\nHost: api.brevo.com\r\napi-key: ";
const head_end = "\r\nAccept: application/json\r\nContent-Type: application/json\r\n" ++
    "User-Agent: coalition-connection\r\nConnection: close\r\nContent-Length: ";
const html_open = "<html><body><pre style=\\\"white-space:pre-wrap;font-family:inherit\\\">";
const html_close = "</pre></body></html>";

/// Room the head takes at most: its fixed parts, the key, and a length of up to ten digits.
const head_size_max: u32 = head_start.len + api_key_size_max + head_end.len + 10 + 4;

/// The longest body: each JSON string's bytes escaped at most two to a byte (a quote, a
/// backslash, a newline or a tab), and the HTML text at most six to a byte (&quot;), with
/// the fixed keys and the HTML wrapper.
const body_size_max: u32 = 256 + 2 * sender_name_size_max + 2 * message.recipient_size_max +
    2 * message.recipient_size_max + 2 * message.subject_size_max + 2 * text_size_max +
    html_open.len + 6 * text_size_max + html_close.len + queue.uuid_text_length +
    unsubscribe_headers_size_max;

/// The longest text a request carries: a message's, and the unsubscribe link's footer that
/// the sender adds to one with a topic (unsubscribe.zig's `withLink`).
pub const text_size_max: u32 = message.text_size_max + unsubscribe.footer_size_max;

/// The unsubscribe headers at their longest: the fixed words, and the URL escaped at most
/// two to a byte.
const unsubscribe_head = ",\"List-Unsubscribe\":\"<";
const unsubscribe_tail = ">\",\"List-Unsubscribe-Post\":\"List-Unsubscribe=One-Click\"";
const unsubscribe_headers_size_max: u32 = unsubscribe_head.len + 2 * unsubscribe.url_size_max + unsubscribe_tail.len;

comptime {
    assert(head_size_max + body_size_max <= request_size_max);
    assert(api_key_size_max <= constants.secret_file_size_max);
}

pub const SettingsError = error{
    /// The API key is longer than 128 bytes or holds a byte that isn't printable ASCII.
    MailApiKeyInvalid,
    /// The sender's address isn't one a message may be sent to.
    MailSenderAddressInvalid,
    /// The sender's name is empty, longer than 64 bytes, not UTF-8 or holds a control
    /// character.
    MailSenderNameInvalid,
};

/// The key and the sender, checked once at startup. The key is wiped in `wipe`.
pub const Settings = struct {
    api_key: [api_key_size_max]u8 = @splat(0),
    api_key_len: u8 = 0,
    sender_address: [message.recipient_size_max]u8 = @splat(0),
    sender_address_len: u8 = 0,
    sender_name: [sender_name_size_max]u8 = @splat(0),
    sender_name_len: u8 = 0,

    /// Checks the key and the sender and copies them into `settings`, in place, so no copy
    /// of the key is left behind on the stack.
    pub fn init(settings: *Settings, api_key: []const u8, sender_address: []const u8, sender_name: []const u8) SettingsError!void {
        settings.* = .{};
        if (api_key.len == 0 or api_key.len > api_key_size_max) return error.MailApiKeyInvalid;
        for (api_key) |byte| {
            if (byte <= ' ' or byte >= 0x7f) return error.MailApiKeyInvalid;
        }
        // The sender's parts pass the same checks as a message's.
        const probe: message.Message = .{ .recipient = sender_address, .subject = sender_name, .text = "-" };
        probe.check() catch |err| return switch (err) {
            error.RecipientInvalid => error.MailSenderAddressInvalid,
            error.SubjectInvalid, error.TextInvalid => error.MailSenderNameInvalid,
        };
        if (sender_name.len > sender_name_size_max) return error.MailSenderNameInvalid;
        settings.api_key_len = @intCast(api_key.len);
        @memcpy(settings.api_key[0..api_key.len], api_key);
        settings.sender_address_len = @intCast(sender_address.len);
        @memcpy(settings.sender_address[0..sender_address.len], sender_address);
        settings.sender_name_len = @intCast(sender_name.len);
        @memcpy(settings.sender_name[0..sender_name.len], sender_name);
        assert(std.mem.eql(u8, settings.apiKey(), api_key));
        assert(settings.sender_address_len >= 3 and settings.sender_name_len > 0);
    }

    pub fn wipe(settings: *Settings) void {
        assert(settings.api_key_len <= api_key_size_max);
        assert(settings.sender_name_len <= sender_name_size_max);
        std.crypto.secureZero(u8, &settings.api_key);
        settings.api_key_len = 0;
    }

    fn apiKey(settings: *const Settings) []const u8 {
        assert(settings.api_key_len > 0);
        assert(settings.api_key_len <= api_key_size_max);
        return settings.api_key[0..settings.api_key_len];
    }
};

/// Writes the request for `mail` with `idempotency_key`, and the unsubscribe link of a
/// message with a topic, into `out`; returns its length.
/// The body goes in first, past the head's room, so the head can name its length; then
/// it moves up behind the head.
pub fn writeRequest(
    settings: *const Settings,
    mail: *const message.Message,
    idempotency_key: *const [queue.uuid_text_length]u8,
    unsubscribe_url: ?[]const u8,
    out: *[request_size_max]u8,
) u32 {
    assert(queue.uuidValid(idempotency_key));
    assert(mail.text.len > 0 and mail.text.len <= text_size_max);
    // The head, the body's length as a u32, and the body at its longest fit.
    comptime assert(head_start.len + api_key_size_max + head_end.len + fits.longest("{d}\r\n\r\n", struct { u32 }) <= head_size_max);
    comptime assert(head_size_max + body_size_max <= request_size_max);
    assert(settings.apiKey().len <= api_key_size_max);
    // writeBody writes at most `body_size_max`: every field escaped to its longest.
    comptime assert(body_size_max <= request_size_max - head_size_max);
    var body: std.Io.Writer = .fixed(out[head_size_max..]);
    writeBody(&body, settings, mail, idempotency_key, unsubscribe_url) catch unreachable;
    const body_len: u32 = @intCast(body.end);
    assert(body_len <= body_size_max);
    var head: std.Io.Writer = .fixed(out[0..head_size_max]);
    head.print("{s}{s}{s}{d}\r\n\r\n", .{ head_start, settings.apiKey(), head_end, body_len }) catch unreachable;
    const head_len: u32 = @intCast(head.end);
    @memmove(out[head_len..][0..body_len], out[head_size_max..][0..body_len]);
    assert(head_len <= head_size_max);
    return head_len + body_len;
}

fn writeBody(
    w: *std.Io.Writer,
    settings: *const Settings,
    mail: *const message.Message,
    idempotency_key: *const [queue.uuid_text_length]u8,
    unsubscribe_url: ?[]const u8,
) std.Io.Writer.Error!void {
    assert(settings.sender_address_len > 0);
    assert(mail.text.len > 0);
    try w.writeAll("{\"sender\":{\"name\":\"");
    try writeJson(w, settings.sender_name[0..settings.sender_name_len]);
    try w.writeAll("\",\"email\":\"");
    try writeJson(w, settings.sender_address[0..settings.sender_address_len]);
    try w.writeAll("\"},\"to\":[{\"email\":\"");
    try writeJson(w, mail.recipient);
    try w.writeAll("\"}],\"subject\":\"");
    try writeJson(w, mail.subject);
    try w.writeAll("\",\"textContent\":\"");
    try writeJson(w, mail.text);
    try w.writeAll("\",\"htmlContent\":\"" ++ html_open);
    try writeHtml(w, mail.text);
    try w.writeAll(html_close ++ "\",\"headers\":{\"idempotencyKey\":\"");
    try w.writeAll(idempotency_key);
    try w.writeAll("\"");
    if (unsubscribe_url) |url| {
        assert(url.len > 0 and url.len <= unsubscribe.url_size_max);
        try w.writeAll(unsubscribe_head);
        try writeJson(w, url);
        try w.writeAll(unsubscribe_tail);
    }
    try w.writeAll("}}");
}

/// A JSON string's contents. The text is UTF-8 with no control character but a newline
/// or a tab (message.zig checked it), so only those and the quote and backslash need it.
fn writeJson(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    assert(text.len > 0);
    assert(text.len <= text_size_max);
    for (text) |byte| switch (byte) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        else => {
            assert(byte >= 0x20);
            try w.writeByte(byte);
        },
    };
}

/// The text escaped as HTML, inside a JSON string: the five HTML characters as entities
/// (none of which needs JSON escaping), and backslashes, newlines and tabs as JSON.
fn writeHtml(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    assert(text.len > 0);
    assert(text.len <= text_size_max);
    for (text) |byte| switch (byte) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&#39;"),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(byte),
    };
}

/// What the queue does with a message after a try.
pub const Outcome = enum {
    /// Accepted, or already accepted under this key: delete the row and count it.
    sent,
    /// No answer, or a busy or broken service: the next try is already scheduled.
    retry,
    /// Refused for good: drop the row.
    drop,
    /// Not enough credits: the row waits an hour, its try given back.
    wait,
    /// The key is refused: sending pauses for an hour, and the row waits too.
    key_refused,
};

pub const Answer = struct {
    outcome: Outcome,
    /// The HTTP status, or 0 when there was no answer.
    status: u16,
};

/// Reads the pool's result for one request. `response` is the reply buffer, which the
/// reply's chunked body may be decoded in place in.
pub fn classify(result: tls.FetchError!u32, response: []u8) Answer {
    assert(response.len == reply_size_max);
    const len = result catch return .{ .outcome = .retry, .status = 0 };
    assert(len <= response.len);
    const answer = reply.parse(response[0..len]) catch return .{ .outcome = .retry, .status = 0 };
    const status = answer.status;
    const outcome: Outcome = switch (status) {
        201, 202 => .sent,
        401, 403 => .key_refused,
        400, 402, 404...428, 430...499 => refusal(status, answer.body),
        else => .retry,
    };
    assert(status >= 100);
    assert(outcome != .key_refused or status == 401 or status == 403);
    return .{ .outcome = outcome, .status = status };
}

/// A 4xx other than a refused key or 429: a duplicate of a request Brevo already took is
/// sent (its validation error `duplicate_parameter` is not one), a lack of credits waits,
/// any other 400 drops the message, and any other code (a wrong endpoint, say) tries again
/// rather than drop the whole queue.
fn refusal(status: u16, body: []const u8) Outcome {
    assert(status >= 400 and status < 500);
    assert(status != 401 and status != 403 and status != 429);
    if (names(body, "duplicate") and !names(body, "duplicate_parameter")) return .sent;
    if (names(body, "not_enough_credits")) return .wait;
    return if (status == 400) .drop else .retry;
}

/// Whether `body` holds `word`, in any case.
fn names(body: []const u8, word: []const u8) bool {
    assert(word.len > 0);
    assert(body.len <= reply_size_max);
    if (body.len < word.len) return false;
    var at: u32 = 0;
    while (at + word.len <= body.len) : (at += 1) {
        if (std.ascii.eqlIgnoreCase(body[at..][0..word.len], word)) return true;
    }
    return false;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const key = "0f1e2d3c-4b5a-4687-9a0b-c1d2e3f40516";

fn testSettings() !Settings {
    var settings: Settings = undefined;
    try settings.init("xkeysib-0123456789abcdef", "auth@example.org", "Example \"Auth\"");
    return settings;
}

test "brevo: the request names the key, the sender, one recipient and the idempotency key" {
    const settings = try testSettings();
    const mail: message.Message = .{ .recipient = "pilot@example.org", .subject = "Hi \"you\"", .text = "a<b> & 'c'\n\\d\te" };
    var out: [request_size_max]u8 = undefined;
    const len = writeRequest(&settings, &mail, key, null, &out);
    const text = out[0..len];
    try testing.expect(std.mem.startsWith(u8, text, "POST /v3/smtp/email HTTP/1.1\r\nHost: api.brevo.com\r\napi-key: xkeysib-0123456789abcdef\r\n"));
    const split = std.mem.find(u8, text, "\r\n\r\n").?;
    const body = text[split + 4 ..];
    var length_line: [40]u8 = undefined;
    const expected_length = try std.fmt.bufPrint(&length_line, "Content-Length: {d}\r\n", .{body.len});
    try testing.expect(std.mem.find(u8, text[0 .. split + 2], expected_length) != null);
    const expected = "{\"sender\":{\"name\":\"Example \\\"Auth\\\"\",\"email\":\"auth@example.org\"}," ++
        "\"to\":[{\"email\":\"pilot@example.org\"}],\"subject\":\"Hi \\\"you\\\"\"," ++
        "\"textContent\":\"a<b> & 'c'\\n\\\\d\\te\"," ++
        "\"htmlContent\":\"" ++ html_open ++ "a&lt;b&gt; &amp; &#39;c&#39;\\n\\\\d\\te" ++ html_close ++ "\"," ++
        "\"headers\":{\"idempotencyKey\":\"" ++ key ++ "\"}}";
    try testing.expectEqualStrings(expected, body);
    // The body is JSON a parser accepts, with the text back as it was.
    var scratch: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const Parsed = struct { textContent: []const u8, to: []const struct { email: []const u8 } };
    const parsed = try std.json.parseFromSliceLeaky(Parsed, fixed.allocator(), body, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(mail.text, parsed.textContent);
    try testing.expectEqual(@as(usize, 1), parsed.to.len);
}

test "brevo: a message with a topic carries its unsubscribe link as one-click headers" {
    const settings = try testSettings();
    const mail: message.Message = .{ .recipient = "pilot@example.org", .subject = "News", .text = "Hello" };
    var out: [request_size_max]u8 = undefined;
    const url = "https://auth.example.org/unsubscribe?u=7&t=alerts&k=1&m=00";
    const len = writeRequest(&settings, &mail, key, url, &out);
    const body = out[std.mem.find(u8, out[0..len], "\r\n\r\n").? + 4 .. len];
    try testing.expect(std.mem.endsWith(u8, body, "\"headers\":{\"idempotencyKey\":\"" ++ key ++
        "\",\"List-Unsubscribe\":\"<" ++ url ++ ">\",\"List-Unsubscribe-Post\":\"List-Unsubscribe=One-Click\"}}"));
    var scratch: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const Headers = struct { @"List-Unsubscribe": []const u8, @"List-Unsubscribe-Post": []const u8 };
    const Parsed = struct { headers: Headers };
    const parsed = try std.json.parseFromSliceLeaky(Parsed, fixed.allocator(), body, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings("<" ++ url ++ ">", parsed.headers.@"List-Unsubscribe");
}

test "brevo: the longest message fits the request buffer" {
    const long_key: [api_key_size_max]u8 = @splat('k');
    var long_address: [message.recipient_size_max]u8 = @splat('a');
    long_address[100] = '@';
    const quotes: [sender_name_size_max]u8 = @splat('"');
    var settings: Settings = undefined;
    try settings.init(&long_key, &long_address, &quotes);
    // A message's longest text with the unsubscribe footer the sender adds.
    const text: [text_size_max]u8 = @splat('"');
    const subject: [message.subject_size_max]u8 = @splat('"');
    var recipient: [message.recipient_size_max]u8 = @splat('r');
    recipient[1] = '@';
    const mail: message.Message = .{ .recipient = &recipient, .subject = &subject, .text = &text };
    var out: [request_size_max]u8 = undefined;
    var url: [unsubscribe.url_size_max]u8 = @splat('"');
    @memcpy(url[0.."https://".len], "https://");
    const len = writeRequest(&settings, &mail, key, &url, &out);
    try testing.expect(len > 8 * text_size_max + 2 * unsubscribe.url_size_max);
    try testing.expect(len <= request_size_max);
}

test "brevo: settings refuse a bad key, address or name" {
    var probe: Settings = undefined;
    try testing.expectError(error.MailApiKeyInvalid, probe.init("", "a@b", "n"));
    try testing.expectError(error.MailApiKeyInvalid, probe.init("a b", "a@b", "n"));
    const too_long_key: [api_key_size_max + 1]u8 = @splat('k');
    try testing.expectError(error.MailApiKeyInvalid, probe.init(&too_long_key, "a@b", "n"));
    try testing.expectError(error.MailSenderAddressInvalid, probe.init("k", "ab", "n"));
    try testing.expectError(error.MailSenderNameInvalid, probe.init("k", "a@b", ""));
    const too_long_name: [sender_name_size_max + 1]u8 = @splat('n');
    try testing.expectError(error.MailSenderNameInvalid, probe.init("k", "a@b", &too_long_name));
    var settings: Settings = undefined;
    try settings.init("k", "a@b", "n");
    settings.wipe();
    try testing.expectEqual(@as(u8, 0), settings.api_key_len);
}

fn answerOf(comptime text: []const u8) Answer {
    var buffer: [reply_size_max]u8 = undefined;
    @memcpy(buffer[0..text.len], text);
    return classify(@as(u32, text.len), &buffer);
}

fn replyText(comptime code: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 {s} X\r\nContent-Length: {d}\r\n\r\n{s}", .{ code, body.len, body });
}

test "brevo: each answer maps to what the queue does next" {
    var buffer: [reply_size_max]u8 = undefined;
    const Case = struct { answer: Answer, outcome: Outcome, status: u16 };
    const cases = [_]Case{
        .{ .answer = answerOf(replyText("201", "{\"messageId\":\"<x@y>\"}")), .outcome = .sent, .status = 201 },
        .{ .answer = answerOf(replyText("202", "")), .outcome = .sent, .status = 202 },
        .{ .answer = answerOf(replyText("400", "{\"code\":\"duplicate_request\"}")), .outcome = .sent, .status = 400 },
        .{ .answer = answerOf(replyText("409", "{\"message\":\"Duplicate idempotency key\"}")), .outcome = .sent, .status = 409 },
        .{ .answer = answerOf(replyText("400", "{\"code\":\"invalid_parameter\"}")), .outcome = .drop, .status = 400 },
        .{ .answer = answerOf(replyText("400", "{\"code\":\"not_enough_credits\"}")), .outcome = .wait, .status = 400 },
        .{ .answer = answerOf(replyText("402", "{\"code\":\"not_enough_credits\"}")), .outcome = .wait, .status = 402 },
        .{ .answer = answerOf(replyText("400", "{\"code\":\"duplicate_parameter\"}")), .outcome = .drop, .status = 400 },
        .{ .answer = answerOf(replyText("404", "{\"code\":\"not_found\"}")), .outcome = .retry, .status = 404 },
        .{ .answer = answerOf(replyText("422", "")), .outcome = .retry, .status = 422 },
        .{ .answer = answerOf(replyText("401", "{\"code\":\"unauthorized\"}")), .outcome = .key_refused, .status = 401 },
        .{ .answer = answerOf(replyText("403", "")), .outcome = .key_refused, .status = 403 },
        .{ .answer = answerOf(replyText("429", "")), .outcome = .retry, .status = 429 },
        .{ .answer = answerOf(replyText("500", "")), .outcome = .retry, .status = 500 },
        .{ .answer = answerOf(replyText("503", "{\"code\":\"duplicate\"}")), .outcome = .retry, .status = 503 },
        .{ .answer = answerOf(replyText("302", "")), .outcome = .retry, .status = 302 },
        .{ .answer = answerOf("HTTP/1.1 2"), .outcome = .retry, .status = 0 },
        .{ .answer = classify(error.Timeout, &buffer), .outcome = .retry, .status = 0 },
        .{ .answer = classify(error.ConnectFailed, &buffer), .outcome = .retry, .status = 0 },
        .{ .answer = classify(error.ResponseTooLarge, &buffer), .outcome = .retry, .status = 0 },
    };
    for (cases) |case| {
        try testing.expectEqual(case.outcome, case.answer.outcome);
        try testing.expectEqual(case.status, case.answer.status);
    }
}
